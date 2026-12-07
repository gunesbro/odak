import Foundation

/// Builds minimal LIF header XML for synthetic series (test target only).
enum SyntheticSeriesXML {
    struct Channel { var bits: Int; var inc: Int }
    struct Dim { var id: Int; var count: Int; var inc: Int }

    static func series(name: String, memory: String, size: Int, channels: [Channel], dims: [Dim]) -> String {
        let ch = channels.map {
            "<ChannelDescription ChannelTag=\"0\" Resolution=\"\($0.bits)\" LUTName=\"\" BytesInc=\"\($0.inc)\"/>"
        }.joined()
        let dm = dims.map {
            "<DimensionDescription DimID=\"\($0.id)\" NumberOfElements=\"\($0.count)\" Length=\"1.0e-005\" BytesInc=\"\($0.inc)\"/>"
        }.joined()
        return "<Element Name=\"\(name)\"><Data><Image><ImageDescription><Channels>\(ch)</Channels><Dimensions>\(dm)</Dimensions></ImageDescription></Image></Data><Memory Size=\"\(size)\" MemoryBlockID=\"\(memory)\"/></Element>"
    }

    static func document(_ elements: String...) -> String {
        "<LMSDataContainerHeader><Element Name=\"file\"><Children>\(elements.joined())</Children></Element></LMSDataContainerHeader>"
    }
}
