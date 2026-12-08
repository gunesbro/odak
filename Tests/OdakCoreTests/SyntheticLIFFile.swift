import Foundation

/// Minimal synthetic .lif writer for OdakCore tests.
///
/// NOTE: reduced copy of `Tests/LIFKitTests/SyntheticLIF.swift` / `SyntheticSeriesXML.swift` (a test
/// target cannot import another test target), extended with several series, LUT names, Z length and a
/// fast pattern fill (large planes are needed by the main-actor responsiveness test).
enum SyntheticLIFFile {
    struct Series {
        var name: String
        var width: Int
        var height: Int
        var channels: Int
        var depth: Int
        var bits = 8
        var luts: [String] = []
        /// Metres, first to last Z plane (negative in some real files).
        var zLength = 1.0e-5
        /// When true the series' memory block is left out, so LIFKit marks it unreadable.
        var missingBlock = false
        /// When true only half of the series' memory block is written (its XML size stays), so LIFKit marks it
        /// truncated.
        var truncatedBlock = false
        /// Square pixels of this size in µm (X and Y lengths set accordingly); nil keeps the 10 µm lengths.
        var pixelSizeMicrons: Double? = nil
        /// Sample values (c, z, x, y) instead of the pattern (masked to the bit depth).
        var pixels: ((Int, Int, Int, Int) -> Int)? = nil
    }

    /// Sample value at (c, z, x, y), masked to the series' bit depth.
    static func value(c: Int, z: Int, x: Int, y: Int, bits: Int) -> Int {
        (x + 2 * y + 37 * c + 11 * z) & ((1 << bits) - 1)
    }

    /// Writes `series` as one .lif file at `url`. Layout per series: x, then y, then channel, then z.
    static func write(_ series: [Series], to url: URL) throws {
        var elements = ""
        var blocks: [(String, Data)] = []
        for (i, s) in series.enumerated() {
            let bps = s.bits > 8 ? 2 : 1
            let planeBytes = s.width * s.height * bps
            let size = planeBytes * s.channels * s.depth
            let memory = "M\(i)"
            let channels = (0..<s.channels).map { c in
                let lut = c < s.luts.count ? s.luts[c] : ""
                return "<ChannelDescription ChannelTag=\"0\" Resolution=\"\(s.bits)\" LUTName=\"\(lut)\" BytesInc=\"\(c * planeBytes)\"/>"
            }.joined()
            let xLength = s.pixelSizeMicrons.map { "\($0 * Double(max(s.width - 1, 1)) * 1e-6)" } ?? "1.0e-005"
            let yLength = s.pixelSizeMicrons.map { "\($0 * Double(max(s.height - 1, 1)) * 1e-6)" } ?? "1.0e-005"
            var dims = "<DimensionDescription DimID=\"1\" NumberOfElements=\"\(s.width)\" Length=\"\(xLength)\" BytesInc=\"\(bps)\"/>"
            dims += "<DimensionDescription DimID=\"2\" NumberOfElements=\"\(s.height)\" Length=\"\(yLength)\" BytesInc=\"\(s.width * bps)\"/>"
            if s.depth > 1 {
                dims += "<DimensionDescription DimID=\"3\" NumberOfElements=\"\(s.depth)\" Length=\"\(s.zLength)\" BytesInc=\"\(planeBytes * s.channels)\"/>"
            }
            elements += "<Element Name=\"\(s.name)\"><Data><Image><ImageDescription><Channels>\(channels)</Channels><Dimensions>\(dims)</Dimensions></ImageDescription></Image></Data><Memory Size=\"\(size)\" MemoryBlockID=\"\(memory)\"/></Element>"
            guard !s.missingBlock else { continue }

            var block = Data(count: size)
            block.withUnsafeMutableBytes { raw in
                let p = raw.bindMemory(to: UInt8.self)
                for z in 0..<s.depth {
                    for c in 0..<s.channels {
                        for y in 0..<s.height {
                            var o = z * planeBytes * s.channels + c * planeBytes + y * s.width * bps
                            for x in 0..<s.width {
                                let v = (s.pixels?(c, z, x, y) ?? value(c: c, z: z, x: x, y: y, bits: s.bits))
                                    & ((1 << s.bits) - 1)
                                p[o] = UInt8(v & 0xff)
                                if bps == 2 { p[o + 1] = UInt8(v >> 8) }
                                o += bps
                            }
                        }
                    }
                }
            }
            blocks.append((memory, s.truncatedBlock ? block.prefix(size / 2) : block))
        }
        let xml = "<LMSDataContainerHeader><Element Name=\"file\"><Children>\(elements)</Children></Element></LMSDataContainerHeader>"
        try container(xml: xml, blocks: blocks).write(to: url)
    }

    private static func container(xml: String, blocks: [(name: String, bytes: Data)]) -> Data {
        var out = Data()
        let xmlUnits = Array(xml.utf16)
        out.append(int32: 0x70)
        out.append(int32: Int32(1 + 4 + xmlUnits.count * 2))
        out.append(0x2a)
        out.append(int32: Int32(xmlUnits.count))
        out.append(utf16: xmlUnits)
        for block in blocks {
            let nameUnits = Array(block.name.utf16)
            out.append(int32: 0x70)
            out.append(int32: Int32(1 + 8 + 1 + 4 + nameUnits.count * 2))
            out.append(0x2a)
            out.append(int64: Int64(block.bytes.count))
            out.append(0x2a)
            out.append(int32: Int32(nameUnits.count))
            out.append(utf16: nameUnits)
            out.append(block.bytes)
        }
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
