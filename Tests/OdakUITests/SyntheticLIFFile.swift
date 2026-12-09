import Foundation

/// Minimal synthetic .lif writer for OdakUI tests.
///
/// NOTE: copy of `Tests/OdakCoreTests/SyntheticLIFFile.swift` (a test target cannot import another test
/// target), itself a reduced copy of `Tests/LIFKitTests/SyntheticLIF.swift` / `SyntheticSeriesXML.swift` (a test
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
        /// Metres, first to last pixel in X and in Y.
        var lengthXY = 1.0e-5
        /// The memory block as laid out by `write` (x, y, channel, z); nil fills it with `value(c:z:x:y:bits:)`.
        var pixels: Data? = nil
    }

    /// Sample value at (c, z, x, y), masked to the series' bit depth.
    static func value(c: Int, z: Int, x: Int, y: Int, bits: Int) -> Int {
        (x + 2 * y + 37 * c + 11 * z) & ((1 << bits) - 1)
    }

    /// Leica's ChannelTag for a dye name (1 red, 2 green, 3 blue; 0 otherwise), so "DAPI", "GFP" and "mRFP" get
    /// their colours as in a real file (a LUT name that is a colour sets it anyway).
    static func channelTag(_ lut: String) -> Int {
        let n = lut.lowercased()
        if n.contains("dapi") || n.contains("hoechst") { return 3 }
        if n.contains("rfp") || n.contains("cherry") { return 1 }
        if n.contains("gfp") { return 2 }
        return 0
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
                return "<ChannelDescription ChannelTag=\"\(channelTag(lut))\" Resolution=\"\(s.bits)\" LUTName=\"\(lut)\" "
                    + "BytesInc=\"\(c * planeBytes)\"/>"
            }.joined()
            var dims = "<DimensionDescription DimID=\"1\" NumberOfElements=\"\(s.width)\" Length=\"\(s.lengthXY)\" BytesInc=\"\(bps)\"/>"
            dims += "<DimensionDescription DimID=\"2\" NumberOfElements=\"\(s.height)\" Length=\"\(s.lengthXY)\" BytesInc=\"\(s.width * bps)\"/>"
            if s.depth > 1 {
                dims += "<DimensionDescription DimID=\"3\" NumberOfElements=\"\(s.depth)\" Length=\"\(s.zLength)\" BytesInc=\"\(planeBytes * s.channels)\"/>"
            }
            elements += "<Element Name=\"\(s.name)\"><Data><Image><ImageDescription><Channels>\(channels)</Channels><Dimensions>\(dims)</Dimensions></ImageDescription></Image></Data><Memory Size=\"\(size)\" MemoryBlockID=\"\(memory)\"/></Element>"
            guard !s.missingBlock else { continue }
            if let pixels = s.pixels {
                precondition(pixels.count == size, "\(s.name): \(pixels.count) bytes of pixels, expected \(size)")
                blocks.append((memory, pixels))
                continue
            }

            var block = Data(count: size)
            block.withUnsafeMutableBytes { raw in
                let p = raw.bindMemory(to: UInt8.self)
                for z in 0..<s.depth {
                    for c in 0..<s.channels {
                        for y in 0..<s.height {
                            var o = z * planeBytes * s.channels + c * planeBytes + y * s.width * bps
                            for x in 0..<s.width {
                                let v = value(c: c, z: z, x: x, y: y, bits: s.bits)
                                p[o] = UInt8(v & 0xff)
                                if bps == 2 { p[o + 1] = UInt8(v >> 8) }
                                o += bps
                            }
                        }
                    }
                }
            }
            blocks.append((memory, block))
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
