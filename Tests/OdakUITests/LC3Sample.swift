import Foundation
import LIFAnalysis

/// A synthetic tandem-LC3 .lif for the Analyze tab's tests, snapshots and the README shot: `SyntheticLC3` images
/// (cells with nuclei and known yellow / red-only puncta) written as one series with channels "DAPI", "GFP" and
/// "mRFP" (12-bit, or 8-bit with `bits`; coloured blue, green and red), square pixels, `depth` slices. Slice `sharpSlice` holds the image; the others hold it at a
/// quarter of its values (an out-of-focus stand-in: a 16× lower Laplacian variance).
enum LC3Sample {
    struct Options {
        var name = "rfp gfp lc3 2"
        var seed: UInt64 = 7
        var cells = 4
        var spots = 6
        /// Width and height (square: the UI tests' writer has one length for X and Y).
        var side = 160
        var pixelSizeMicrons = 0.5
        var depth = 3
        var sharpSlice = 1
        var luts = ["DAPI", "GFP", "mRFP"]
        /// 12 (two bytes per sample) or 8 (one; the values scaled to 0…255).
        var bits = 12
        /// Fraction of the mRFP plane (top rows) set to the maximum value (a saturation warning).
        var saturatedFraction = 0.0
        /// The nuclear (DAPI) channel is all zeros: no nuclei are found.
        var blankNuclei = false
    }

    struct Written {
        let url: URL
        let fixture: SyntheticLC3.Fixture
        let options: Options
    }

    /// The preset matching the default scale (spot σ₁ = 1 px at 0.5 µm/px).
    static let spotSizeMicrons = 0.5

    static func write(to url: URL, _ o: Options = Options()) throws -> Written {
        let f = SyntheticLC3.make(seed: o.seed, cells: o.cells, spots: o.spots, width: o.side, height: o.side,
                                  pixelSizeMicrons: o.pixelSizeMicrons)
        try SyntheticLIFFile.write([series(f, o)], to: url)
        return Written(url: url, fixture: f, options: o)
    }

    /// Several series in one file (each its own fixture).
    static func write(to url: URL, series options: [Options]) throws -> [Written] {
        let fixtures = options.map {
            SyntheticLC3.make(seed: $0.seed, cells: $0.cells, spots: $0.spots, width: $0.side, height: $0.side,
                              pixelSizeMicrons: $0.pixelSizeMicrons)
        }
        try SyntheticLIFFile.write(zip(fixtures, options).map { series($0, $1) }, to: url)
        return zip(fixtures, options).map { Written(url: url, fixture: $0, options: $1) }
    }

    static func series(_ f: SyntheticLC3.Fixture, _ o: Options) -> SyntheticLIFFile.Series {
        let w = f.width, h = f.height, channels = o.luts.count
        let bytes = o.bits > 8 ? 2 : 1
        let maximum = (1 << o.bits) - 1
        var s = SyntheticLIFFile.Series(name: o.name, width: w, height: h, channels: channels, depth: o.depth,
                                        bits: o.bits, luts: o.luts)
        s.lengthXY = o.pixelSizeMicrons * Double(w - 1) * 1e-6
        s.zLength = Double(max(o.depth - 1, 1)) * 1e-6
        let saturatedRows = Int((Double(h) * o.saturatedFraction).rounded(.up))
        var block = Data(count: w * h * bytes * channels * o.depth)
        block.withUnsafeMutableBytes { raw in
            let p = raw.bindMemory(to: UInt8.self)
            for z in 0..<o.depth {
                for c in 0..<channels {
                    let lut = o.luts[c]
                    let image = lut == "DAPI" ? f.nuclei : lut == "GFP" ? f.green : f.red
                    for y in 0..<h {
                        var o2 = ((z * channels + c) * h + y) * w * bytes
                        for x in 0..<w {
                            var v = lut == "DAPI" && o.blankNuclei ? 0 : Int(image[x, y])
                            if bytes == 1 { v = min(v * 255 / 4095, 255) }
                            if lut == "mRFP", y < saturatedRows { v = maximum }
                            if z != o.sharpSlice { v /= 4 }
                            p[o2] = UInt8(v & 0xff)
                            if bytes == 2 { p[o2 + 1] = UInt8(v >> 8) }
                            o2 += bytes
                        }
                    }
                }
            }
        }
        s.pixels = block
        return s
    }
}
