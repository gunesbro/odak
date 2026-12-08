// Copy of Tests/LIFAnalysisTests/SyntheticLC3.swift (a test target cannot import another one; keep in sync).
import LIFAnalysis

/// Deterministic synthetic tandem-LC3 (mCherry-GFP-LC3) images with known cells and puncta, for tests.
///
/// Pure arithmetic (SplitMix64, no libm), so a seed gives bit-identical images on Linux and macOS and in the Java
/// port used to make ImageJ reference outputs. Other test targets may copy this file as is; it needs only
/// `Image2D`, `CellMask` and `SpotClass` from LIFAnalysis.
///
/// Layout: `cells` elliptical cells on a grid, each with a nucleus (nuclei channel) and `spots` puncta that
/// alternate red-only (red ≫ green) and yellow (green ≥ red). Values are raw integers (0…`maxValue`, default
/// 12-bit). Puncta have a Moffat-like profile `a / (1 + d²/s²)²`, s = 2 px, and keep ≥ 8 px from each other and
/// ≥ 4 px from the cell edge.
enum SyntheticLC3 {
    /// One ground-truth punctum: its centre pixel, cell id, peak amplitudes above the cytoplasm, and the class
    /// the auto-QC counter should give it with default parameters.
    struct TruthSpot: Equatable {
        let x: Int
        let y: Int
        let cell: Int
        let redAmplitude: Double
        let greenAmplitude: Double
        let expected: SpotClass
    }

    struct Fixture {
        let width: Int
        let height: Int
        /// The intended scale (spotSize 0.1 µm → σ₁ = 1 px, σ₂ = 5 px at the default 0.1 µm).
        let pixelSizeMicrons: Double
        let red: Image2D<Float>
        let green: Image2D<Float>
        let nuclei: Image2D<Float>
        /// Ground-truth cells, ids 1…n.
        let cells: [CellMask]
        let spots: [TruthSpot]
    }

    /// Levels (raw units).
    static let background = (red: 60.0, green: 80.0)
    static let cytoplasm = (red: 200.0, green: 250.0)
    static let redOnly = (red: 1600.0, green: 100.0)
    static let yellow = (red: 1200.0, green: 1400.0)
    static let nucleus = (inside: 1500.0, outside: 50.0)
    static let noiseAmplitude = 12.0
    static let spotScale = 2.0

    static func make(seed: UInt64, cells: Int = 4, spots: Int = 6, width: Int = 192, height: Int = 160,
                     pixelSizeMicrons: Double = 0.1, maxValue: Double = 4095) -> Fixture {
        var rng = SplitMix64(seed: seed)
        let n = max(cells, 0)
        var cols = 1
        while cols * cols < n { cols += 1 }
        let rows = n == 0 ? 1 : (n + cols - 1) / cols
        let tileW = width / cols, tileH = height / rows
        var ellipses: [(cx: Double, cy: Double, rx: Double, ry: Double)] = []
        for c in 0..<n {
            let col = c % cols, row = c / cols
            let cx = Double(col * tileW) + Double(tileW) / 2 + (rng.uniform() * 4 - 2)
            let cy = Double(row * tileH) + Double(tileH) / 2 + (rng.uniform() * 4 - 2)
            let rx = Double(tileW) * (0.38 + rng.uniform() * 0.04)
            let ry = Double(tileH) * (0.38 + rng.uniform() * 0.04)
            ellipses.append((cx, cy, rx, ry))
        }
        func inside(_ e: (cx: Double, cy: Double, rx: Double, ry: Double), _ x: Double, _ y: Double,
                    shrink: Double = 0, scale: Double = 1) -> Bool {
            let dx = (x - e.cx) / (e.rx * scale - shrink), dy = (y - e.cy) / (e.ry * scale - shrink)
            return dx * dx + dy * dy <= 1
        }
        var truth: [TruthSpot] = []
        for (c, e) in ellipses.enumerated() {
            var placed = 0, attempts = 0
            while placed < spots && attempts < 400 {
                attempts += 1
                let x = Int((e.cx - e.rx + rng.uniform() * 2 * e.rx).rounded(.down))
                let y = Int((e.cy - e.ry + rng.uniform() * 2 * e.ry).rounded(.down))
                guard x >= 0, y >= 0, x < width, y < height, inside(e, Double(x), Double(y), shrink: 4) else { continue }
                guard truth.allSatisfy({ ($0.x - x) * ($0.x - x) + ($0.y - y) * ($0.y - y) >= 64 }) else { continue }
                let isRed = placed % 2 == 0
                let amp = isRed ? redOnly : yellow
                truth.append(TruthSpot(x: x, y: y, cell: c + 1, redAmplitude: amp.red, greenAmplitude: amp.green,
                                       expected: isRed ? .red : .yellow))
                placed += 1
            }
        }
        var red = [Double](repeating: background.red, count: width * height)
        var green = [Double](repeating: background.green, count: width * height)
        var nuc = [Double](repeating: nucleus.outside, count: width * height)
        var masks = [[Bool]](repeating: [Bool](repeating: false, count: width * height), count: n)
        for y in 0..<height {
            for x in 0..<width {
                let i = y * width + x
                for (c, e) in ellipses.enumerated() where inside(e, Double(x), Double(y)) {
                    masks[c][i] = true
                    red[i] = cytoplasm.red
                    green[i] = cytoplasm.green
                    if inside(e, Double(x), Double(y), scale: 0.35) { nuc[i] = nucleus.inside }
                }
            }
        }
        let window = 12, s2 = spotScale * spotScale
        for t in truth {
            for y in max(t.y - window, 0)...min(t.y + window, height - 1) {
                for x in max(t.x - window, 0)...min(t.x + window, width - 1) {
                    let d2 = Double((x - t.x) * (x - t.x) + (y - t.y) * (y - t.y))
                    let q = 1 + d2 / s2
                    red[y * width + x] += t.redAmplitude / (q * q)
                    green[y * width + x] += t.greenAmplitude / (q * q)
                }
            }
        }
        func finish(_ a: [Double], _ rng: inout SplitMix64) -> Image2D<Float> {
            var out = [Float](repeating: 0, count: a.count)
            for i in 0..<a.count {
                let noise = (rng.uniform() + rng.uniform() + rng.uniform() + rng.uniform() - 2) * noiseAmplitude
                let v = (a[i] + noise + 0.5).rounded(.down)
                out[i] = Float(min(max(v, 0), maxValue))
            }
            return Image2D(width: width, height: height, pixels: out)
        }
        let redImage = finish(red, &rng)
        let greenImage = finish(green, &rng)
        let nucleiImage = finish(nuc, &rng)
        let cellMasks = masks.enumerated().map { CellMask(id: $0.offset + 1, width: width, height: height, bits: $0.element) }
        return Fixture(width: width, height: height, pixelSizeMicrons: pixelSizeMicrons, red: redImage,
                       green: greenImage, nuclei: nucleiImage, cells: cellMasks, spots: truth)
    }

    /// SplitMix64 (Steele, Lea & Flood 2014).
    struct SplitMix64 {
        var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        /// Uniform in [0, 1) with 53 random bits.
        mutating func uniform() -> Double { Double(next() >> 11) * 0x1p-53 }
    }
}
