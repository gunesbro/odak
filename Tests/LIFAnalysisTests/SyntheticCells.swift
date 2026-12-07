import LIFAnalysis

/// Deterministic synthetic nuclei + cytoplasm scenes with ground truth, for the segmentation tests (and later
/// fixtures). Only +, −, ×, ÷ and sqrt are used, so every platform produces bit-identical images.
///
/// Nuclei are ellipses whose brightness falls from the centre (200 → 150) with a smoothstep edge ~3 px wide; cells
/// are larger concentric ellipses (`cellScale` × the nucleus axes) whose cytoplasm dims away from the nucleus,
/// with a dark seam where two cells meet. Ground truth: a nucleus owns the pixels inside its ellipse (where two
/// overlap, the brighter one); a cell owns the pixels inside its ellipse nearest (in normalised radius) to it.
struct SyntheticCells {
    struct Spec: Sendable {
        var cx: Double
        var cy: Double
        /// Semi-axes in pixels along `direction` and across it.
        var a: Double
        var b: Double
        /// Orientation of the `a` axis as an integer vector (normalised internally).
        var direction: (Double, Double) = (1, 0)
        var cellScale: Double = 2.0
    }

    let width: Int
    let height: Int
    /// 0.5 µm/px for the scenes here (the default 8–40 µm diameter range becomes 16–80 px).
    var pixelSizeMicrons = 0.5
    let dapi: Image2D<Float>
    let red: Image2D<Float>
    let green: Image2D<Float>
    /// Ground truth, id = spec index + 1; empty masks are kept so ids line up with specs.
    let nuclei: [CellMask]
    let cells: [CellMask]

    /// The standard 256² scene: six cells, nuclei 1 and 2 touching, cells 1–2 and 5–6 touching.
    static let standardSpecs: [Spec] = [
        Spec(cx: 70, cy: 70, a: 15, b: 11, direction: (1, 0), cellScale: 2.2),
        Spec(cx: 96, cy: 74, a: 13, b: 11, direction: (12, 5), cellScale: 2.2),
        Spec(cx: 180, cy: 70, a: 14, b: 12, direction: (5, 12), cellScale: 2.0),
        Spec(cx: 70, cy: 185, a: 16, b: 10, direction: (-5, 12), cellScale: 2.0),
        Spec(cx: 175, cy: 180, a: 14, b: 12, direction: (12, 7), cellScale: 2.1),
        Spec(cx: 203, cy: 196, a: 13, b: 10, direction: (8, 9), cellScale: 1.9),
    ]

    /// A nucleus crossing the left border whose cell touches cell 2's, plus a free cell.
    static let borderSpecs: [Spec] = [
        Spec(cx: 10, cy: 120, a: 14, b: 11),
        Spec(cx: 62, cy: 120, a: 14, b: 11),
        Spec(cx: 180, cy: 120, a: 14, b: 12, direction: (0, 1)),
    ]

    static func standard(seed: UInt64 = 1) -> SyntheticCells {
        make(seed: seed, width: 256, height: 256, specs: standardSpecs)
    }

    /// Cells tiled on a jittered grid for performance runs. `scale` = 1: 0.5 µm/px, pitch 64 px (dense, ~25 µm
    /// cells edge to edge); `scale` = 2: 0.25 µm/px, pitch 128 px (the same cells at a typical 40× sampling).
    static func tiled(seed: UInt64, width: Int, height: Int, scale: Double = 1) -> SyntheticCells {
        var rng = SyntheticRandom(seed: seed)
        var specs = [Spec]()
        let pitch = 64 * scale, start = 40 * scale
        var y = start
        while y < Double(height) - 24 * scale {
            var x = start
            while x < Double(width) - 24 * scale {
                specs.append(Spec(cx: x + scale * rng.uniform(-6, 6), cy: y + scale * rng.uniform(-6, 6),
                                  a: scale * rng.uniform(12, 15), b: scale * rng.uniform(9, 11),
                                  direction: (rng.uniform(-1, 1), rng.uniform(0.2, 1)), cellScale: rng.uniform(1.8, 2.1)))
                x += pitch
            }
            y += pitch
        }
        var scene = make(seed: seed, width: width, height: height, specs: specs)
        scene.pixelSizeMicrons = 0.5 / scale
        return scene
    }

    static func make(seed: UInt64, width: Int, height: Int, specs: [Spec], noise: Double = 2) -> SyntheticCells {
        let n = width * height
        var dapi = [Float](repeating: 0, count: n)
        var red = [Float](repeating: 0, count: n)
        var green = [Float](repeating: 0, count: n)
        var nucleusOwner = [Int](repeating: 0, count: n)
        var cellOwner = [Int](repeating: 0, count: n)
        let frames: [(c: Double, s: Double)] = specs.map { spec in
            let len = (spec.direction.0 * spec.direction.0 + spec.direction.1 * spec.direction.1).squareRoot()
            return len > 0 ? (spec.direction.0 / len, spec.direction.1 / len) : (1, 0)
        }
        let extents = specs.map { max($0.a, $0.b) * $0.cellScale * 1.6 + 4 }
        func smooth(_ d: Double, _ w: Double) -> Double {
            let s = min(max(0.5 - d / (2 * w), 0), 1)
            return s * s * (3 - 2 * s)
        }
        for py in 0..<height {
            for px in 0..<width {
                let x = Double(px) + 0.5, y = Double(py) + 0.5
                var nucleusMax = 0.0, nucleusBest = 0, nucleusInside = false
                var rMin = Double.infinity, rSecond = Double.infinity, owner = -1, ownerRn = 0.0
                for (k, spec) in specs.enumerated() {
                    // Far specs cannot reach this pixel (their cell ellipse ends well before): skip them.
                    if abs(x - spec.cx) > extents[k] || abs(y - spec.cy) > extents[k] { continue }
                    let (c, s) = frames[k]
                    let u = (x - spec.cx) * c + (y - spec.cy) * s
                    let v = -(x - spec.cx) * s + (y - spec.cy) * c
                    let rn = ((u / spec.a) * (u / spec.a) + (v / spec.b) * (v / spec.b)).squareRoot()
                    let clamped = min(rn, 1)
                    let value = 200 * (1 - 0.25 * clamped * clamped) * smooth((rn - 1) * min(spec.a, spec.b), 1.5)
                    if value > nucleusMax {
                        nucleusMax = value
                        nucleusBest = k + 1
                    }
                    if rn <= 1 { nucleusInside = true }
                    let ca = spec.a * spec.cellScale, cb = spec.b * spec.cellScale
                    let rc = ((u / ca) * (u / ca) + (v / cb) * (v / cb)).squareRoot()
                    if rc < rMin {
                        rSecond = rMin
                        rMin = rc
                        owner = k
                        ownerRn = rn
                    } else if rc < rSecond {
                        rSecond = rc
                    }
                }
                let i = py * width + px
                if nucleusInside && nucleusBest > 0 { nucleusOwner[i] = nucleusBest }
                var cyto = 0.0
                if owner >= 0 {
                    if rMin <= 1 { cellOwner[i] = owner + 1 }
                    let radius = min(specs[owner].a, specs[owner].b) * specs[owner].cellScale
                    let edge = smooth((rMin - 1) * radius, 1.5)
                    let t = max(ownerRn - 1, 0) * 0.9
                    let fall = 0.45 + 0.55 / (1 + t + t * t / 2)
                    var seam = 1.0
                    if rSecond.isFinite {
                        let z = (rSecond - rMin) * radius / 1.2
                        seam = 1 - 0.85 / (1 + z * z + z * z * z * z / 2)
                    }
                    cyto = 150 * fall * edge * seam
                }
                dapi[i] = Float(12 + nucleusMax)
                red[i] = Float(5 + cyto)
                green[i] = Float(4 + 0.7 * cyto)
            }
        }
        var rng = SyntheticRandom(seed: seed)
        for i in 0..<n { dapi[i] += Float(rng.uniform(-noise, noise)) }
        for i in 0..<n { red[i] += Float(rng.uniform(-noise, noise)) }
        for i in 0..<n { green[i] += Float(rng.uniform(-noise, noise)) }
        func masks(_ owner: [Int]) -> [CellMask] {
            specs.indices.map { k in
                CellMask(id: k + 1, width: width, height: height, bits: owner.map { $0 == k + 1 })
            }
        }
        return SyntheticCells(width: width, height: height,
                              dapi: Image2D(width: width, height: height, pixels: dapi),
                              red: Image2D(width: width, height: height, pixels: red),
                              green: Image2D(width: width, height: height, pixels: green),
                              nuclei: masks(nucleusOwner), cells: masks(cellOwner))
    }
}

/// A 64-bit LCG (Knuth's MMIX constants) → uniform doubles in [0, 1).
struct SyntheticRandom {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> Double {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Double(state >> 11) / Double(UInt64(1) << 53)
    }

    mutating func uniform(_ lo: Double, _ hi: Double) -> Double { lo + (hi - lo) * next() }
}

/// Intersection over union of two masks.
func segmentationIoU(_ a: CellMask, _ b: CellMask) -> Double {
    var inter = 0, union = 0
    for i in 0..<a.bits.count {
        if a.bits[i] && b.bits[i] { inter += 1 }
        if a.bits[i] || b.bits[i] { union += 1 }
    }
    return union == 0 ? 0 : Double(inter) / Double(union)
}

/// For each non-empty ground-truth mask, the best IoU among the predictions.
func bestIoUs(truth: [CellMask], predicted: [CellMask]) -> [Double] {
    truth.filter { $0.area > 0 }.map { t in predicted.map { segmentationIoU(t, $0) }.max() ?? 0 }
}
