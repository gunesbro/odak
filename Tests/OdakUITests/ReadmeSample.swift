import Foundation

/// A deterministic synthetic "fluorescence cells" file for the README screenshots (`ReadmeSnapshotTests`).
///
/// Six 512 × 512 series of three 8-bit channels in two experiments: Blue = nuclei (soft ellipses with darker
/// nucleoli), Green = cytoplasm with a brighter membrane rim, Red = small bright puncta (cytoplasmic vesicles
/// in the HeLa series, nuclear ki67 foci in the fibroblasts). Cells drift in and out of focus over Z (brightness
/// and size change a little, puncta sit at their own depths), so the Z bar and the max projection look real.
/// Everything comes from a fixed-seed PRNG: no image data is committed and nothing is copied from real images.
enum ReadmeSample {
    static let fileName = "20261206_HeLa fibroblast panel.lif"

    /// Built once per test run (a few seconds in a debug build) and shared by the README tests.
    static let series: [SyntheticLIFFile.Series] = specs.map(makeSeries)

    static func write(to url: URL) throws {
        try SyntheticLIFFile.write(series, to: url)
    }

    // MARK: Series

    enum Kind {
        /// Rounded epithelial cells (HeLa), puncta in the cytoplasm.
        case epithelial
        /// Long aligned fibroblasts, ki67 foci in the nucleus.
        case fibroblast
    }

    private struct Spec {
        var name: String
        var kind: Kind
        var seed: UInt64
        var depth: Int
        /// Metres across the 512 pixels (pixel size × 512).
        var lengthXY: Double
        /// Metres from the first to the last Z plane.
        var zLength: Double
    }

    private static let side = 512

    private static let specs: [Spec] = [
        Spec(name: "HeLa DAPI GFP mCherry 40x", kind: .epithelial, seed: 11, depth: 8, lengthXY: 7.27e-5, zLength: 7.0e-6),
        Spec(name: "HeLa DAPI GFP mCherry 40x 1", kind: .epithelial, seed: 12, depth: 6, lengthXY: 7.27e-5, zLength: 5.0e-6),
        Spec(name: "HeLa DAPI GFP mCherry 40x 2", kind: .epithelial, seed: 13, depth: 1, lengthXY: 7.27e-5, zLength: 1.0e-6),
        Spec(name: "Fibroblast ki67 63x", kind: .fibroblast, seed: 23, depth: 5, lengthXY: 4.62e-5, zLength: 4.0e-6),
        Spec(name: "Fibroblast ki67 63x 1", kind: .fibroblast, seed: 24, depth: 1, lengthXY: 4.62e-5, zLength: 1.0e-6),
        Spec(name: "Fibroblast ki67 63x 2", kind: .fibroblast, seed: 25, depth: 3, lengthXY: 4.62e-5, zLength: 2.0e-6),
    ]

    private static func makeSeries(_ spec: Spec) -> SyntheticLIFFile.Series {
        var s = SyntheticLIFFile.Series(name: spec.name, width: side, height: side, channels: 3, depth: spec.depth,
                                        luts: ["Blue", "Green", "Red"])
        s.zLength = spec.zLength
        s.lengthXY = spec.lengthXY
        s.pixels = render(spec)
        return s
    }

    // MARK: Cells

    private struct Punctum {
        /// Position in the cell's (or nucleus's) own frame, -1…1 along each semi-axis.
        var u: Double, v: Double
        /// Depth, -1 (first plane) … 1 (last plane).
        var z: Double
        var amplitude: Double
        var sigma: Double
    }

    private struct Cell {
        var cx = 0.0, cy = 0.0, a = 0.0, b = 0.0, theta = 0.0
        /// Depth of best focus, -1…1.
        var zc = 0.0
        var brightness = 1.0
        var phase1 = 0.0, phase2 = 0.0
        /// Nucleus semi-axes and offset from the cell centre (cell frame, pixels).
        var na = 0.0, nb = 0.0, nx = 0.0, ny = 0.0
        var nucleusBrightness = 1.0
        var nucleoli: [(u: Double, v: Double)] = []
        var puncta: [Punctum] = []
        var punctaInNucleus = false
    }

    private static func makeCells(_ kind: Kind, _ rng: inout SplitMix64) -> [Cell] {
        var out: [Cell] = []
        let w = Double(side)
        switch kind {
        case .epithelial:
            let spacing = w / 4
            for j in 0..<5 {
                for i in 0..<5 {
                    if rng.unit() < 0.12 { _ = rng.unit(); continue }
                    var c = Cell()
                    c.cx = (Double(i) - 0.3) * spacing + rng.range(-22, 22) + spacing * 0.5 * Double(j % 2)
                    c.cy = (Double(j) - 0.3) * spacing + rng.range(-22, 22)
                    c.a = rng.range(48, 64)
                    c.b = rng.range(36, 50)
                    c.theta = rng.range(0, .pi)
                    out.append(c)
                }
            }
        case .fibroblast:
            let base = rng.range(-0.4, 0.4)
            for j in 0..<6 {
                for i in 0..<3 {
                    if rng.unit() < 0.12 { _ = rng.unit(); continue }
                    var c = Cell()
                    c.cx = (Double(i) + 0.5) * w / 3 + rng.range(-40, 40) + Double(j % 2) * 50
                    c.cy = (Double(j) + 0.5) * w / 6 + rng.range(-14, 14)
                    c.a = rng.range(80, 110)
                    c.b = rng.range(20, 28)
                    c.theta = base + rng.range(-0.3, 0.3)
                    out.append(c)
                }
            }
        }
        for k in out.indices {
            var c = out[k]
            c.zc = rng.range(-0.35, 0.35)
            c.brightness = rng.range(0.75, 1.1)
            c.phase1 = rng.range(0, 2 * .pi)
            c.phase2 = rng.range(0, 2 * .pi)
            switch kind {
            case .epithelial:
                c.na = c.a * rng.range(0.42, 0.50)
                c.nb = c.b * rng.range(0.50, 0.60)
            case .fibroblast:
                c.na = 17 * rng.range(0.9, 1.1)
                c.nb = c.b * 0.62
                c.punctaInNucleus = true
            }
            c.nx = rng.range(-0.15, 0.15) * c.a
            c.ny = rng.range(-0.10, 0.10) * c.b
            c.nucleusBrightness = rng.range(0.7, 1.0)
            c.nucleoli = (0..<2).map { _ -> (u: Double, v: Double) in (rng.range(-0.4, 0.4), rng.range(-0.4, 0.4)) }
            let count = kind == .epithelial ? Int(rng.range(8, 16)) : Int(rng.range(3, 7))
            let reach = kind == .epithelial ? 0.85 : 0.7
            c.puncta = (0..<count).map { _ in
                let r = rng.unit().squareRoot() * reach
                let phi = rng.range(0, 2 * .pi)
                return Punctum(u: r * cos(phi), v: r * sin(phi), z: rng.range(-1, 1), amplitude: rng.range(0.6, 1.0),
                               sigma: kind == .epithelial ? rng.range(1.6, 2.8) : rng.range(2.0, 3.2))
            }
            out[k] = c
        }
        return out
    }

    // MARK: Rendering

    private static func sigmoid(_ t: Double) -> Double { 1 / (1 + exp(-t)) }

    /// The series' memory block: x, then y, then channel (Blue, Green, Red), then z.
    private static func render(_ spec: Spec) -> Data {
        var rng = SplitMix64(seed: spec.seed &* 0x9E37_79B9)
        let cells = makeCells(spec.kind, &rng)
        let n = side * side
        var data = Data(count: n * 3 * spec.depth)
        var blue = [Double](repeating: 0, count: n)
        var green = [Double](repeating: 0, count: n)
        var red = [Double](repeating: 0, count: n)
        data.withUnsafeMutableBytes { raw in
            let out = raw.bindMemory(to: UInt8.self)
            for z in 0..<spec.depth {
                let zf = spec.depth == 1 ? 0 : 2 * Double(z) / Double(spec.depth - 1) - 1
                for i in 0..<n {
                    blue[i] = 0
                    green[i] = 0
                    red[i] = 0
                }
                blue.withUnsafeMutableBufferPointer { b in
                    green.withUnsafeMutableBufferPointer { g in
                        red.withUnsafeMutableBufferPointer { r in
                            for cell in cells {
                                stamp(cell, zf: zf, depth: spec.depth, blue: b, green: g, red: r)
                            }
                        }
                    }
                }
                // Offset, read noise and a little shot noise.
                for (c, plane) in [blue, green, red].enumerated() {
                    let base = z * n * 3 + c * n
                    for i in 0..<n {
                        let v = plane[i]
                        let noisy = v + 0.025 + rng.gaussian() * (0.012 + 0.04 * max(v, 0).squareRoot())
                        out[base + i] = UInt8(max(0, min(255, (noisy * 255).rounded())))
                    }
                }
            }
        }
        return data
    }

    private static func stamp(_ c: Cell, zf: Double, depth: Int, blue: UnsafeMutableBufferPointer<Double>,
                              green: UnsafeMutableBufferPointer<Double>, red: UnsafeMutableBufferPointer<Double>) {
        let dz = zf - c.zc
        let s = 1 - 0.10 * dz * dz
        let focus = exp(-dz * dz / 0.9) * c.brightness
        let nucleusFocus = exp(-dz * dz / 0.6) * c.nucleusBrightness
        let ct = cos(c.theta), st = sin(c.theta)
        let ncx = c.cx + c.nx * ct - c.ny * st, ncy = c.cy + c.nx * st + c.ny * ct
        let reach = max(c.a, c.b) * s * 1.45
        let x0 = max(0, Int(c.cx - reach)), x1 = min(side - 1, Int(c.cx + reach))
        let y0 = max(0, Int(c.cy - reach)), y1 = min(side - 1, Int(c.cy + reach))
        if x0 <= x1, y0 <= y1 {
            for y in y0...y1 {
                for x in x0...x1 {
                    let i = y * side + x
                    // Cytoplasm and membrane: an ellipse with a wobbly outline.
                    let dx = Double(x) - c.cx, dy = Double(y) - c.cy
                    let u = (dx * ct + dy * st) / (c.a * s), v = (-dx * st + dy * ct) / (c.b * s)
                    let phi = atan2(v, u)
                    let r = (u * u + v * v).squareRoot()
                        / (1 + 0.07 * sin(3 * phi + c.phase1) + 0.04 * sin(5 * phi + c.phase2))
                    if r < 1.4 {
                        let inner = sigmoid((1 - r) / 0.05)
                        let rim = exp(-((r - 0.96) / 0.07) * ((r - 0.96) / 0.07))
                        green[i] += focus * (0.26 * inner + 0.5 * rim)
                        red[i] += focus * 0.05 * inner
                    }
                    // Nucleus with two darker nucleoli.
                    let ndx = Double(x) - ncx, ndy = Double(y) - ncy
                    let nu = (ndx * ct + ndy * st) / (c.na * s), nv = (-ndx * st + ndy * ct) / (c.nb * s)
                    let rn = (nu * nu + nv * nv).squareRoot()
                    if rn < 1.6 {
                        var nucleus = sigmoid((1 - rn) / 0.07)
                        for o in c.nucleoli {
                            let d2 = (nu - o.u) * (nu - o.u) + (nv - o.v) * (nv - o.v)
                            nucleus *= 1 - 0.35 * exp(-d2 / (2 * 0.18 * 0.18))
                        }
                        blue[i] += 0.9 * nucleusFocus * nucleus
                    }
                }
            }
        }
        // Puncta: small Gaussian spots, each in focus at its own depth.
        for p in c.puncta {
            let (ax, bx, ox, oy) = c.punctaInNucleus ? (c.na, c.nb, ncx, ncy) : (c.a, c.b, c.cx, c.cy)
            let px = ox + p.u * ax * ct - p.v * bx * st
            let py = oy + p.u * ax * st + p.v * bx * ct
            let weight = depth > 1 ? exp(-(zf - p.z) * (zf - p.z) / (2 * 0.3 * 0.3)) : 0.8
            let amplitude = p.amplitude * weight
            guard amplitude > 0.01 else { continue }
            let rad = p.sigma * 4
            let qx0 = max(0, Int(px - rad)), qx1 = min(side - 1, Int(px + rad))
            let qy0 = max(0, Int(py - rad)), qy1 = min(side - 1, Int(py + rad))
            guard qx0 <= qx1, qy0 <= qy1 else { continue }
            for y in qy0...qy1 {
                for x in qx0...qx1 {
                    let dx = Double(x) - px, dy = Double(y) - py
                    red[y * side + x] += amplitude * exp(-(dx * dx + dy * dy) / (2 * p.sigma * p.sigma))
                }
            }
        }
    }
}

/// SplitMix64: small, fast and fully deterministic across platforms.
struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Uniform in [0, 1).
    mutating func unit() -> Double {
        Double(next() >> 11) * 0x1p-53
    }

    mutating func range(_ low: Double, _ high: Double) -> Double {
        low + (high - low) * unit()
    }

    /// Approximately standard normal: the sum of four 16-bit uniforms from one draw, centred and scaled.
    mutating func gaussian() -> Double {
        let bits = next()
        var sum = 0.0
        for k in 0..<4 { sum += Double((bits >> (16 * UInt64(k))) & 0xFFFF) / 65536 }
        return (sum - 2) * 3.0.squareRoot()
    }
}
