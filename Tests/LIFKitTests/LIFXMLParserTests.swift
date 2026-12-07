import XCTest
@testable import LIFKit

final class LIFXMLParserTests: XCTestCase {
    private func image(name: String, channels: String, dims: String, memory: String = "MemBlock_1", size: Int = 100) -> String {
        """
        <Element Name="\(name)"><Data><Image><ImageDescription><Channels>\(channels)</Channels><Dimensions>\(dims)</Dimensions></ImageDescription></Image></Data><Memory Size="\(size)" MemoryBlockID="\(memory)"/></Element>
        """
    }
    private func ch(_ res: Int, tag: Int, lut: String = "", inc: Int = 0) -> String {
        "<ChannelDescription ChannelTag=\"\(tag)\" Resolution=\"\(res)\" LUTName=\"\(lut)\" BytesInc=\"\(inc)\"/>"
    }
    private let xyDims = """
        <DimensionDescription DimID="1" NumberOfElements="11" Length="1.0e-005" BytesInc="1"/>\
        <DimensionDescription DimID="2" NumberOfElements="21" Length="4.0e-005" BytesInc="11"/>
        """

    func testParsesRealExcerpt() throws {
        // Read next to the source file rather than via `Bundle.module`: SwiftPM 5.10 on Linux generates a
        // resource accessor that fails complete concurrency checking.
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/sp8-header-excerpt.xml")
        let xml = try String(contentsOf: url, encoding: .utf8)
        let all = try LIFXMLParser.series(from: xml)
        XCTAssertEqual(all.count, 1)
        let s = try XCTUnwrap(all.first)
        XCTAssertEqual(s.name, "rfp gfp lc3 ")
        XCTAssertEqual(s.width, 1024)
        XCTAssertEqual(s.height, 1024)
        XCTAssertEqual(s.depth, 5)
        XCTAssertEqual(s.memoryBlockName, "MemBlock_407")
        XCTAssertEqual(s.memorySize, 15728640)
        XCTAssertEqual(s.channels.count, 3)
        XCTAssertEqual(s.channels.map(\.bitDepth), [8, 8, 8])
        XCTAssertEqual(s.channels.map(\.bytesInc), [0, 1048576, 2097152])
        XCTAssertEqual(s.channels.map(\.defaultLUT), [.blue, .green, .red])
        XCTAssertEqual(s.pixelSizeMicrons.x, 0.1420, accuracy: 0.001)
        XCTAssertEqual(s.pixelSizeMicrons.y, 0.1420, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(s.zStepMicrons), 3.648, accuracy: 0.01)
        XCTAssertTrue(try XCTUnwrap(s.metadata.objective).contains("40x/1.30"))
        XCTAssertEqual(s.metadata.immersion, "OIL")
        XCTAssertEqual(s.metadata.systemType, "TCS SP8")
        XCTAssertEqual(s.metadata.magnification, 40)
        XCTAssertEqual(s.metadata.numericalAperture, 1.3)
        XCTAssertTrue(s.metadata.lasers.contains("Solid State 405 nm"))
        XCTAssertEqual(s.metadata.microscopeModel, "DMI8-CS")
        XCTAssertEqual(s.path, [])
    }

    func testSinglePlaneHasDepthOne() throws {
        let xml = "<LMSDataContainerHeader>\(image(name: "a", channels: ch(8, tag: 0), dims: xyDims))</LMSDataContainerHeader>"
        let s = try XCTUnwrap(LIFXMLParser.series(from: xml).first)
        XCTAssertEqual(s.depth, 1)
        XCTAssertEqual(s.frames, 1)
        XCTAssertEqual(s.tiles, 1)
        XCTAssertNil(s.zStepMicrons)
        XCTAssertEqual(s.width, 11)
        XCTAssertEqual(s.height, 21)
        XCTAssertEqual(s.pixelSizeMicrons.x, 1.0, accuracy: 1e-9)
        XCTAssertEqual(s.pixelSizeMicrons.y, 2.0, accuracy: 1e-9)
    }

    func testSixteenBitAndRGBTags() throws {
        let chans = ch(16, tag: 1) + ch(16, tag: 2) + ch(16, tag: 3)
        let xml = "<LMSDataContainerHeader>\(image(name: "a", channels: chans, dims: xyDims))</LMSDataContainerHeader>"
        let s = try XCTUnwrap(LIFXMLParser.series(from: xml).first)
        XCTAssertEqual(s.channels.map(\.bytesPerSample), [2, 2, 2])
        XCTAssertEqual(s.channels.map(\.bitDepth), [16, 16, 16])
        XCTAssertEqual(s.channels.map(\.defaultLUT), [.red, .green, .blue])
    }

    func testUntaggedChannelsCycleLUTs() throws {
        let chans = (0..<4).map { ch(8, tag: 0, inc: $0) }.joined()
        let xml = "<LMSDataContainerHeader>\(image(name: "a", channels: chans, dims: xyDims))</LMSDataContainerHeader>"
        let s = try XCTUnwrap(LIFXMLParser.series(from: xml).first)
        XCTAssertEqual(s.channels.map(\.defaultLUT), [.red, .green, .blue, .cyan])
    }

    func testDuplicateNamesGetDistinctIDs() throws {
        let one = image(name: "rfp gfp lc3 ", channels: ch(8, tag: 0), dims: xyDims, memory: "MemBlock_1")
        let two = image(name: "rfp gfp lc3 ", channels: ch(8, tag: 0), dims: xyDims, memory: "MemBlock_2")
        let xml = "<LMSDataContainerHeader><Element Name=\"file\"><Children>\(one)\(two)</Children></Element></LMSDataContainerHeader>"
        let all = try LIFXMLParser.series(from: xml)
        XCTAssertEqual(all.map(\.id), [0, 1])
        XCTAssertEqual(all.map(\.name), ["rfp gfp lc3 ", "rfp gfp lc3 "])
        XCTAssertEqual(all.map(\.memoryBlockName), ["MemBlock_1", "MemBlock_2"])
    }

    func testNestedCollectionsKeepPath() throws {
        let leaf = image(name: "img", channels: ch(8, tag: 0), dims: xyDims)
        let xml = """
        <LMSDataContainerHeader><Element Name="file"><Children>\
        <Element Name="Day14"><Memory Size="0" MemoryBlockID=""/><Children>\(leaf)</Children></Element>\
        </Children></Element></LMSDataContainerHeader>
        """
        let all = try LIFXMLParser.series(from: xml)
        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(all[0].path, ["Day14"])
        XCTAssertEqual(all[0].name, "img")
    }

    func testSkipsElementsWithoutImage() throws {
        let xml = """
        <LMSDataContainerHeader><Element Name="file"><Memory Size="0" MemoryBlockID=""/><Children>\
        <Element Name="folder"><Memory Size="0" MemoryBlockID=""/><Children/></Element>\
        </Children></Element></LMSDataContainerHeader>
        """
        XCTAssertEqual(try LIFXMLParser.series(from: xml).count, 0)
    }

    func testMalformedXMLThrowsBadXML() {
        XCTAssertThrowsError(try LIFXMLParser.series(from: "<a><b></a>")) { error in
            guard case LIFError.badXML = error else { return XCTFail("wrong error \(error)") }
        }
    }
}
