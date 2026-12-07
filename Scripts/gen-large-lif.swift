// Writes a large synthetic Leica .lif for performance runs, with the same container and XML layout as
// LIFKit's test files (Tests/LIFKitTests/SyntheticLIF.swift, Tests/OdakCoreTests/SyntheticLIFFile.swift):
// one XML header block, then one memory block per series; samples laid out x, then y, then channel, then z.
//
//   swiftc -O Scripts/gen-large-lif.swift -o /tmp/gen-large-lif && /tmp/gen-large-lif out.lif [--gb 2]
//   (or, slower: swift Scripts/gen-large-lif.swift out.lif)
//
// Default: 60 series × 1024² × 3 channels × 12 Z, 8-bit = 2.26 GB. `--gb N` scales the series count.
// Content is deterministic: soft blobs per channel that fade in and out over Z, plus xorshift noise.
import Foundation

let width = 1024, height = 1024, channels = 3, depth = 12
let planeBytes = width * height
let seriesBytes = planeBytes * channels * depth

var args = Array(CommandLine.arguments.dropFirst())
var gigabytes = 2.0
if let i = args.firstIndex(of: "--gb"), i + 1 < args.count, let gb = Double(args[i + 1]) {
    gigabytes = gb
    args.removeSubrange(i...(i + 1))
}
guard args.count == 1 else {
    FileHandle.standardError.write(Data("usage: gen-large-lif <out.lif> [--gb N]\n".utf8))
    exit(2)
}
let outPath = args[0]
// 60 series for the default 2 GB (2.26 GB on disk), proportionally more or fewer otherwise.
let seriesCount = max(1, Int((gigabytes / 2 * 60).rounded()))

// MARK: XML header

let luts = ["Red", "Green", "Blue"]
var elements = ""
for s in 0..<seriesCount {
    let ch = (0..<channels).map { c in
        "<ChannelDescription DataType=\"0\" ChannelTag=\"0\" Resolution=\"8\" LUTName=\"\(luts[c])\" BytesInc=\"\(c * planeBytes)\"/>"
    }.joined()
    let dims = "<DimensionDescription DimID=\"1\" NumberOfElements=\"\(width)\" Length=\"1.4984e-004\" BytesInc=\"1\"/>"
        + "<DimensionDescription DimID=\"2\" NumberOfElements=\"\(height)\" Length=\"1.4984e-004\" BytesInc=\"\(width)\"/>"
        + "<DimensionDescription DimID=\"3\" NumberOfElements=\"\(depth)\" Length=\"1.1e-005\" BytesInc=\"\(planeBytes * channels)\"/>"
    let name = String(format: "Region %03d", s + 1)
    elements += "<Element Name=\"\(name)\"><Data><Image><ImageDescription><Channels>\(ch)</Channels>"
        + "<Dimensions>\(dims)</Dimensions></ImageDescription></Image></Data>"
        + "<Memory Size=\"\(seriesBytes)\" MemoryBlockID=\"MemBlock_\(s)\"/></Element>"
}
let xml = "<LMSDataContainerHeader><Element Name=\"perf.lif\"><Children>\(elements)</Children></Element></LMSDataContainerHeader>"

// MARK: Container writer

guard FileManager.default.createFile(atPath: outPath, contents: nil),
      let out = FileHandle(forWritingAtPath: outPath) else {
    FileHandle.standardError.write(Data("cannot create \(outPath)\n".utf8))
    exit(1)
}

func int32(_ v: Int) -> Data { withUnsafeBytes(of: UInt32(truncatingIfNeeded: v).littleEndian) { Data($0) } }
func int64(_ v: Int) -> Data { withUnsafeBytes(of: UInt64(truncatingIfNeeded: v).littleEndian) { Data($0) } }
func utf16(_ s: String) -> Data {
    var d = Data(capacity: s.utf16.count * 2)
    for u in s.utf16 { d.append(UInt8(u & 0xff)); d.append(UInt8(u >> 8)) }
    return d
}

var header = Data()
let xmlUnits = xml.utf16.count
header += int32(0x70) + int32(1 + 4 + xmlUnits * 2) + Data([0x2a]) + int32(xmlUnits) + utf16(xml)
out.write(header)

// MARK: Pixel data

/// Sum of a few soft discs for one series and channel (0…1), computed once and reused for every Z.
func blobField(series: Int, channel: Int) -> [Float] {
    var rng = UInt64(0x9E37_79B9_7F4A_7C15) &* UInt64(series * 7 + channel + 1)
    func next() -> Float {
        rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17
        return Float(rng % 10_000) / 10_000
    }
    var field = [Float](repeating: 0, count: planeBytes)
    for _ in 0..<10 {
        let cx = next() * Float(width), cy = next() * Float(height)
        let r = 30 + next() * 90
        let inv = 1 / (2 * r * r)
        let x0 = max(0, Int(cx - 3 * r)), x1 = min(width - 1, Int(cx + 3 * r))
        let y0 = max(0, Int(cy - 3 * r)), y1 = min(height - 1, Int(cy + 3 * r))
        guard x0 <= x1, y0 <= y1 else { continue }
        for y in y0...y1 {
            let dy = Float(y) - cy
            for x in x0...x1 {
                let dx = Float(x) - cx
                field[y * width + x] += expf(-(dx * dx + dy * dy) * inv)
            }
        }
    }
    return field
}

let start = Date()
var plane = [UInt8](repeating: 0, count: planeBytes)
for s in 0..<seriesCount {
    let name = "MemBlock_\(s)"
    let nameUnits = name.utf16.count
    out.write(int32(0x70) + int32(1 + 8 + 1 + 4 + nameUnits * 2) + Data([0x2a]) + int64(seriesBytes) + Data([0x2a])
              + int32(nameUnits) + utf16(name))
    let fields = (0..<channels).map { blobField(series: s, channel: $0) }
    var noise = UInt64(0xD1B5_4A32_D192_ED03) &+ UInt64(s)
    for z in 0..<depth {
        // Blobs are brightest in the middle of the stack.
        let dz = Float(z) - Float(depth - 1) / 2
        let gain = 200 * expf(-dz * dz / 18)
        for c in 0..<channels {
            let field = fields[c]
            plane.withUnsafeMutableBufferPointer { p in
                for i in 0..<planeBytes {
                    noise ^= noise << 13; noise ^= noise >> 7; noise ^= noise << 17
                    let v = 12 + Float(noise & 15) + gain * field[i]
                    p[i] = UInt8(min(255, v))
                }
            }
            plane.withUnsafeBytes { out.write(Data($0)) }
        }
    }
    if s % 10 == 9 || s == seriesCount - 1 {
        print(String(format: "series %d/%d written (%.1f s)", s + 1, seriesCount, Date().timeIntervalSince(start)))
    }
}
out.closeFile()
let bytes = (try? FileManager.default.attributesOfItem(atPath: outPath))?[.size] as? Int ?? 0
print("wrote \(outPath): \(seriesCount) series, \(bytes) bytes")
