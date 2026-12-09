import Foundation

/// Minimal uncompressed little-endian 8- or 16-bit TIFF writer for the reference tools.
enum TIFFWriter {
    private struct Entry {
        let tag: UInt16
        let type: UInt16   // 2 ASCII, 3 SHORT, 4 LONG, 5 RATIONAL
        let count: UInt32
        let value: UInt32  // inline SHORT/LONG value, or an offset
    }

    /// An ImageJ hyperstack: `planes` are the channels (in ImageJ order, 1-based channel c = planes[c-1]), one slice,
    /// one frame, stored contiguously as ImageJ's own TiffEncoder does. The ImageDescription says `mode=composite`, so
    /// ImageJ opens it as a CompositeImage in Composite mode, and `unit=micron` with X/YResolution = 1e6 / (pixel size
    /// × 1e6) as a rational (ImageJ reads pixelWidth = 1 / (num / den)). The caller checks that this reproduces the
    /// pixel size exactly.
    static func imageJHyperstack(planes: [[UInt16]], width: Int, height: Int, pixelSizeMicrons: Double,
                                 bitsPerSample: Int = 16) -> Data {
        let description = "ImageJ=1.54f\nimages=\(planes.count)\nchannels=\(planes.count)\nmode=composite\nunit=micron\nloop=false\n"
        let resolution = resolutionRational(pixelSizeMicrons)
        return write(planes: planes, width: width, height: height, bits: bitsPerSample, description: description,
                     resolution: resolution)
    }

    /// A plain single-plane grayscale TIFF (CellProfiler reads it through Bio-Formats; no ImageJ metadata).
    /// 8-bit samples are stored as bytes (Bio-Formats then reports uint8 and CellProfiler divides by 255).
    static func plain(_ plane: [UInt16], width: Int, height: Int, bitsPerSample: Int = 16) -> Data {
        write(planes: [plane], width: width, height: height, bits: bitsPerSample, description: nil, resolution: nil)
    }

    /// (numerator, denominator) as ImageJ's TiffEncoder writes them: (int)(1/pixelWidth × 1e6) / 1e6.
    static func resolutionRational(_ pixelSize: Double) -> (UInt32, UInt32) {
        (UInt32((1.0 / pixelSize * 1_000_000).rounded(.down)), 1_000_000)
    }

    /// The pixel size ImageJ's TiffDecoder computes from that rational: 1.0 / (num / den).
    static func pixelSizeReadBack(_ pixelSize: Double) -> Double {
        let r = resolutionRational(pixelSize)
        return 1.0 / (Double(r.0) / Double(r.1))
    }

    private static func write(planes: [[UInt16]], width: Int, height: Int, bits: Int, description: String?,
                              resolution: (UInt32, UInt32)?) -> Data {
        precondition(bits == 8 || bits == 16, "bits per sample")
        let bytesPerSample = bits / 8
        let planeBytes = width * height * bytesPerSample
        let descBytes: [UInt8] = description.map { Array($0.utf8) + [0] } ?? []
        func entries(_ index: Int, descOffset: Int, ratOffset: Int, dataOffset: Int) -> [Entry] {
            var e: [Entry] = [
                Entry(tag: 254, type: 4, count: 1, value: 0),
                Entry(tag: 256, type: 4, count: 1, value: UInt32(width)),
                Entry(tag: 257, type: 4, count: 1, value: UInt32(height)),
                Entry(tag: 258, type: 3, count: 1, value: UInt32(bits)),
                Entry(tag: 259, type: 3, count: 1, value: 1),
                Entry(tag: 262, type: 3, count: 1, value: 1),
            ]
            if index == 0, !descBytes.isEmpty {
                e.append(Entry(tag: 270, type: 2, count: UInt32(descBytes.count), value: UInt32(descOffset)))
            }
            e += [
                Entry(tag: 273, type: 4, count: 1, value: UInt32(dataOffset + index * planeBytes)),
                Entry(tag: 277, type: 3, count: 1, value: 1),
                Entry(tag: 278, type: 4, count: 1, value: UInt32(height)),
                Entry(tag: 279, type: 4, count: 1, value: UInt32(planeBytes)),
            ]
            if resolution != nil {
                e += [
                    Entry(tag: 282, type: 5, count: 1, value: UInt32(ratOffset)),
                    Entry(tag: 283, type: 5, count: 1, value: UInt32(ratOffset + 8)),
                    Entry(tag: 296, type: 3, count: 1, value: 1),
                ]
            }
            return e
        }
        func ifdSize(_ index: Int) -> Int { 2 + entries(index, descOffset: 0, ratOffset: 0, dataOffset: 0).count * 12 + 4 }

        // Layout: header, IFD 0, description, rationals, IFDs 1…, pixel data (contiguous planes).
        let ifd0 = 8
        let descOffset = ifd0 + ifdSize(0)
        var ratOffset = descOffset + descBytes.count
        if ratOffset % 2 == 1 { ratOffset += 1 }
        var next = ratOffset + (resolution == nil ? 0 : 16)
        var ifdOffsets = [ifd0]
        for i in 1..<max(planes.count, 1) {
            ifdOffsets.append(next)
            next += ifdSize(i)
        }
        let dataOffset = next
        var out = [UInt8](repeating: 0, count: dataOffset + planes.count * planeBytes)
        func put16(_ v: UInt16, _ at: Int) { out[at] = UInt8(v & 0xFF); out[at + 1] = UInt8(v >> 8) }
        func put32(_ v: UInt32, _ at: Int) { for b in 0..<4 { out[at + b] = UInt8((v >> (8 * UInt32(b))) & 0xFF) } }
        out[0] = 0x49; out[1] = 0x49
        put16(42, 2)
        put32(UInt32(ifd0), 4)
        for (i, offset) in ifdOffsets.enumerated() {
            let list = entries(i, descOffset: descOffset, ratOffset: ratOffset, dataOffset: dataOffset)
            put16(UInt16(list.count), offset)
            var o = offset + 2
            for e in list {
                put16(e.tag, o)
                put16(e.type, o + 2)
                put32(e.count, o + 4)
                if e.type == 3 { put16(UInt16(e.value), o + 8) } else { put32(e.value, o + 8) }
                o += 12
            }
            put32(i + 1 < ifdOffsets.count ? UInt32(ifdOffsets[i + 1]) : 0, o)
        }
        for (i, b) in descBytes.enumerated() { out[descOffset + i] = b }
        if let r = resolution {
            put32(r.0, ratOffset); put32(r.1, ratOffset + 4)
            put32(r.0, ratOffset + 8); put32(r.1, ratOffset + 12)
        }
        for (p, plane) in planes.enumerated() {
            precondition(plane.count == width * height, "plane size")
            let base = dataOffset + p * planeBytes
            if bytesPerSample == 1 {
                for (i, v) in plane.enumerated() {
                    precondition(v <= 255, "8-bit sample above 255")
                    out[base + i] = UInt8(v)
                }
            } else {
                for (i, v) in plane.enumerated() { put16(v, base + 2 * i) }
            }
        }
        return Data(out)
    }
}
