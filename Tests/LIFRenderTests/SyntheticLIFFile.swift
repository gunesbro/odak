import Foundation
import LIFKit

/// Minimal synthetic .lif builder for render tests.
///
/// NOTE: duplicated (in reduced form) from `Tests/LIFKitTests/SyntheticLIF.swift` and
/// `SyntheticSeriesXML.swift`, because a test target cannot import another test target.
enum SyntheticLIFFile {
    /// Writes a one-series file (dims X, Y, Z; `channels` channels of `bits` bits) to a temp dir and opens it.
    /// `value(channel, z, x, y)` gives each sample. Layout: x contiguous, then y, then channel, then z.
    /// Caller removes `file.url` when done.
    static func make(width: Int, height: Int, channels: Int, depth: Int, bits: Int = 8,
                     value: (_ c: Int, _ z: Int, _ x: Int, _ y: Int) -> UInt16) throws -> LIFFile {
        let bps = bits > 8 ? 2 : 1
        let planeBytes = width * height * bps
        let size = planeBytes * channels * depth
        var block = Data(count: size)
        for z in 0..<depth {
            for c in 0..<channels {
                for y in 0..<height {
                    for x in 0..<width {
                        let v = value(c, z, x, y)
                        let o = z * planeBytes * channels + c * planeBytes + y * width * bps + x * bps
                        block[o] = UInt8(v & 0xff)
                        if bps == 2 { block[o + 1] = UInt8(v >> 8) }
                    }
                }
            }
        }
        let ch = (0..<channels).map {
            "<ChannelDescription ChannelTag=\"0\" Resolution=\"\(bits)\" LUTName=\"\" BytesInc=\"\($0 * planeBytes)\"/>"
        }.joined()
        let dims = [(1, width, bps), (2, height, width * bps), (3, depth, planeBytes * channels)].map {
            "<DimensionDescription DimID=\"\($0.0)\" NumberOfElements=\"\($0.1)\" Length=\"1.0e-005\" BytesInc=\"\($0.2)\"/>"
        }.joined()
        let xml = "<LMSDataContainerHeader><Element Name=\"file\"><Children><Element Name=\"s\"><Data><Image><ImageDescription><Channels>\(ch)</Channels><Dimensions>\(dims)</Dimensions></ImageDescription></Image></Data><Memory Size=\"\(size)\" MemoryBlockID=\"M1\"/></Element></Children></Element></LMSDataContainerHeader>"

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("odak-render-\(UUID().uuidString).lif")
        try container(xml: xml, block: ("M1", block)).write(to: url)
        return try LIFFile(url: url)
    }

    private static func container(xml: String, block: (name: String, bytes: Data)) -> Data {
        var out = Data()
        let xmlUnits = Array(xml.utf16)
        out.append(int32: 0x70)
        out.append(int32: Int32(1 + 4 + xmlUnits.count * 2))
        out.append(0x2a)
        out.append(int32: Int32(xmlUnits.count))
        out.append(utf16: xmlUnits)
        let nameUnits = Array(block.name.utf16)
        out.append(int32: 0x70)
        out.append(int32: Int32(1 + 8 + 1 + 4 + nameUnits.count * 2))
        out.append(0x2a)
        out.append(int64: Int64(block.bytes.count))
        out.append(0x2a)
        out.append(int32: Int32(nameUnits.count))
        out.append(utf16: nameUnits)
        out.append(block.bytes)
        return out
    }
}

private extension Data {
    mutating func append(int32 v: Int32) {
        let u = UInt32(bitPattern: v)
        for i in 0..<4 { append(UInt8((u >> UInt32(8 * i)) & 0xff)) }
    }

    mutating func append(int64 v: Int64) {
        let u = UInt64(bitPattern: v)
        for i in 0..<8 { append(UInt8((u >> UInt64(8 * i)) & 0xff)) }
    }

    mutating func append(utf16 units: [UInt16]) {
        for u in units {
            append(UInt8(u & 0xff))
            append(UInt8(u >> 8))
        }
    }
}
