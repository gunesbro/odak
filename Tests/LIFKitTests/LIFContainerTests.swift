import XCTest
@testable import LIFKit

final class LIFContainerTests: XCTestCase {
    private let xml = "<LMSDataContainerHeader Version=\"2\"><Element Name=\"é\"/></LMSDataContainerHeader>"

    private func sample() -> Data {
        SyntheticLIF.make(xml: xml, blocks: [
            (name: "MemBlock_1", bytes: Data((0..<16).map { UInt8($0) })),
            (name: "MemBlock_2", bytes: Data()),
        ])
    }

    func testParsesHeaderAndBlocks() throws {
        let data = sample()
        let c = try LIFContainer.parse(data)
        XCTAssertEqual(c.headerXML, xml)
        XCTAssertEqual(c.blocks.count, 2)
        let b1 = try XCTUnwrap(c.blocks["MemBlock_1"])
        XCTAssertEqual(b1.size, 16)
        XCTAssertEqual(data[b1.offset], 0)
        XCTAssertEqual(data[b1.offset + 15], 15)
        let b2 = try XCTUnwrap(c.blocks["MemBlock_2"])
        XCTAssertEqual(b2.size, 0)
        XCTAssertEqual(b2.offset, data.count)
    }

    func testRejectsNonLIF() {
        XCTAssertThrowsError(try LIFContainer.parse(Data("hello".utf8))) {
            XCTAssertEqual($0 as? LIFError, .notALIF)
        }
        XCTAssertThrowsError(try LIFContainer.parse(Data("hello world, not a lif".utf8))) {
            XCTAssertEqual($0 as? LIFError, .notALIF)
        }
    }

    /// An interrupted copy keeps the blocks before the cut (Review Focus 4).
    func testTruncatedTrailingHeaderKeepsEarlierBlocks() throws {
        let data = sample()
        let c = try LIFContainer.parse(Data(data.prefix(data.count - 5)))  // inside MemBlock_2's header
        XCTAssertEqual(c.headerXML, xml)
        XCTAssertEqual(c.blocks.count, 1)
        XCTAssertEqual(c.blocks["MemBlock_1"]?.size, 16)
    }

    func testTruncatedPayloadRecordsPresentBytes() throws {
        let one = SyntheticLIF.make(xml: xml, blocks: [(name: "MemBlock_1", bytes: Data((0..<16).map { UInt8($0) }))])
        let c = try LIFContainer.parse(Data(one.prefix(one.count - 6)))  // mid-payload
        let b = try XCTUnwrap(c.blocks["MemBlock_1"])
        XCTAssertEqual(b.size, 10)
        XCTAssertEqual(b.offset + b.size, one.count - 6)
    }

    func testTruncatedHeaderXMLReported() {
        let data = sample()
        XCTAssertThrowsError(try LIFContainer.parse(Data(data.prefix(20)))) { error in
            guard case LIFError.truncated = error else { return XCTFail("expected truncated, got \(error)") }
        }
    }

    func testBadBlockMagicReported() {
        var data = sample()
        let xmlBytes = xml.utf16.count * 2
        let firstBlock = 4 + 4 + 1 + 4 + xmlBytes
        data[firstBlock] = 0x00
        XCTAssertThrowsError(try LIFContainer.parse(data)) {
            XCTAssertEqual($0 as? LIFError, .badBlockHeader(at: firstBlock))
        }
    }
}
