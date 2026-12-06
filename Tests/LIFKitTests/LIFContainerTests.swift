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

    func testTruncatedBlockReported() {
        let data = sample()
        let cut = data.prefix(data.count - 5)
        XCTAssertThrowsError(try LIFContainer.parse(Data(cut))) { error in
            guard case LIFError.truncated = error else {
                return XCTFail("expected truncated, got \(error)")
            }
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
