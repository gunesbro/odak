import LIFAnalysis

/// "Real-like" 8-bit fixtures: synthetic scenes built to reproduce the aggregate statistics of real 8-bit confocal
/// tandem mRFP-GFP-LC3 data (see Tests/Fixtures/analysis/README.md): 8-bit quantisation, background clipped at the
/// black level, saturated red plateaus (flat maxima at 255), saturated DAPI, dim green (G/R ≈ 0.1–0.2 at red
/// spots), spots straddling R = G·rThresh, very dense puncta, nuclei 11–25 µm with touching / merged groups and
/// small DAPI debris below the diameter range. Pixel 0.1419 µm, the macro's default parameters.
///
/// Unlike `edges`, nothing here depends on Odak's own analysis code: every value is planted (only +, −, ×, ÷, sqrt
/// and rounding, so the bytes are the same on every platform), so a change in LIFAnalysis never changes these files.
extension FixtureGenerator {
    struct Real8Nucleus: Sendable {
        var cx: Double
        var cy: Double
        var a: Double
        var b: Double
        var direction: (Double, Double)
        /// DAPI dome height in grey levels before texture and clipping (> 255 saturates the centre).
        var peak: Double
        var cellScale: Double
        /// False: no texture, so a mirror-symmetric pair of such nuclei stays mirror-symmetric.
        var textured = true
    }

    /// A small DAPI blob without a cell (2–8 µm, below the 8 µm minimum diameter).
    struct Real8Debris: Sendable {
        var cx: Double
        var cy: Double
        var radius: Double
        var peak: Double
    }

    /// An engineered plateau of constant R and G, `width` × `height` pixels. With `square` set, a 40 px (plateau + 18 px
    /// each side) square of constant (red, green) is painted around it first, so the plateau and everything the
    /// median (radius 1) and the DoG (ImageJ kernel radius ≤ 17 px at σ₂ ≈ 3.52 px) see around it are mirror-symmetric:
    /// an even-sized plateau then gives a flat DoG maximum (several pixels of exactly equal value), which exercises
    /// Find Maxima's plateau handling. Odd-sized plateaus without a square: after the 3×3 median the centre keeps
    /// exactly R and G.
    struct Real8Plateau: Sendable {
        var kind: EngineeredKind
        var red: UInt16
        var green: UInt16
        var width: Int
        var height: Int
        var square: (red: UInt16, green: UInt16)? = nil
    }

    static let ratioPlateaus = [Real8Plateau(kind: .ratioTie, red: 150, green: 75, width: 3, height: 3),
                                Real8Plateau(kind: .ratioAbove, red: 151, green: 75, width: 3, height: 3),
                                Real8Plateau(kind: .ratioBelow, red: 149, green: 75, width: 3, height: 3)]
    static let saturatedPlateaus = [Real8Plateau(kind: .saturatedRed, red: 255, green: 127, width: 3, height: 3),
                                    Real8Plateau(kind: .saturatedYellow, red: 255, green: 128, width: 3, height: 3)]

    struct Real8Spec: Sendable {
        var name: String
        var description: String
        var seed: UInt64
        var width: Int
        var height: Int
        var pixelSizeMicrons = 0.1419
        var nuclei: [Real8Nucleus]
        var debris: [Real8Debris]
        /// Relative amplitude of the nuclear texture (value noise, 14 px grid).
        var texture: Double
        /// Offsets (grey levels; negative = background clipped at 0), cytoplasm levels and noise amplitudes
        /// (sum of four uniforms − 2, times the amplitude: SD = 0.577 × amplitude).
        var blueOffset: Double
        var blueNoise: Double
        var redOffset: Double
        var redCytoplasm: Double
        var redNoise: Double
        var greenOffset: Double
        var greenCytoplasm: Double
        var greenNoise: Double
        var falloff = 0.9
        var fallFloor = 0.3
        var punctaPerCell: Int
        var minSpotDistance: Double
        /// Red punctum amplitude: min + (max − min)·u³ (most dim, a few above 255: saturated plateaus).
        var amplitudeMin: Double
        var amplitudeMax: Double
        /// Amplitude cap of the green-rich puncta (keeps green dim, as measured).
        var greenRichCap: Double
        var punctumScale: Double
        /// Engineered plateaus, one of each per cell where there is room (best effort: `generate` prints how many of
        /// each kind were placed against the number asked for; with rThresh = 2: R = 2·G yellow, 2·G + 1 red,
        /// 2·G − 1 yellow; 255 with G = 127 red, G = 128 yellow).
        var plateaus: [Real8Plateau]
        var puncta = PunctaParameters()
    }

    static let real8Specs: [Real8Spec] = [
        // Background clipped to 0 in red and blue, no red noise above the black level, dim DAPI (low Otsu threshold),
        // a handful of saturated red pixels, no saturated DAPI.
        Real8Spec(name: "real8-clipped",
                  description: "8-bit, zero-clipped background, dim nuclei, few saturated red pixels (0.1419 µm/px).",
                  seed: 211, width: 512, height: 512,
                  nuclei: [Real8Nucleus(cx: 130, cy: 140, a: 48, b: 40, direction: (1, 0.3), peak: 38, cellScale: 2.0),
                           Real8Nucleus(cx: 380, cy: 120, a: 44, b: 38, direction: (0.3, 1), peak: 34, cellScale: 2.1),
                           Real8Nucleus(cx: 140, cy: 390, a: 52, b: 42, direction: (1, -0.4), peak: 42, cellScale: 1.9),
                           Real8Nucleus(cx: 390, cy: 380, a: 46, b: 40, direction: (1, 1), peak: 36, cellScale: 2.0)],
                  debris: [Real8Debris(cx: 260, cy: 262, radius: 12, peak: 30),
                           Real8Debris(cx: 250, cy: 40, radius: 18, peak: 40)],
                  texture: 0.3, blueOffset: -4, blueNoise: 4, redOffset: -8, redCytoplasm: 40, redNoise: 12,
                  greenOffset: 3.5, greenCytoplasm: 6, greenNoise: 5,
                  punctaPerCell: 130, minSpotDistance: 4, amplitudeMin: 45, amplitudeMax: 255, greenRichCap: 120,
                  punctumScale: 1.6,
                  plateaus: ratioPlateaus
                      + [Real8Plateau(kind: .flatPlateau, red: 200, green: 20, width: 4, height: 4, square: (0, 3)),
                         Real8Plateau(kind: .flatPlateau, red: 200, green: 20, width: 6, height: 4, square: (0, 3))]),
        // Red background ≈ 13 with noise SD ≈ 9, many saturated red plateaus, saturated DAPI, a merged group of three
        // nuclei, debris.
        Real8Spec(name: "real8-saturated",
                  description: "8-bit, noisy red background, many saturated red plateaus, saturated DAPI, merged nuclei (0.1419 µm/px).",
                  seed: 223, width: 512, height: 512,
                  nuclei: [Real8Nucleus(cx: 120, cy: 130, a: 50, b: 42, direction: (1, 0.2), peak: 250, cellScale: 2.0),
                           Real8Nucleus(cx: 200, cy: 160, a: 46, b: 40, direction: (0.4, 1), peak: 200, cellScale: 1.9),
                           Real8Nucleus(cx: 150, cy: 60, a: 40, b: 36, direction: (1, 0.4), peak: 170, cellScale: 2.0),
                           Real8Nucleus(cx: 400, cy: 130, a: 55, b: 45, direction: (1, -0.3), peak: 150, cellScale: 1.9),
                           Real8Nucleus(cx: 150, cy: 400, a: 45, b: 40, direction: (1, 0.5), peak: 120, cellScale: 2.0),
                           Real8Nucleus(cx: 390, cy: 390, a: 60, b: 48, direction: (1, 1), peak: 150, cellScale: 1.8)],
                  debris: [Real8Debris(cx: 280, cy: 280, radius: 10, peak: 200),
                           Real8Debris(cx: 300, cy: 470, radius: 20, peak: 120),
                           Real8Debris(cx: 30, cy: 260, radius: 8, peak: 150)],
                  texture: 0.35, blueOffset: -2, blueNoise: 6, redOffset: 13, redCytoplasm: 60, redNoise: 18,
                  greenOffset: 3.5, greenCytoplasm: 14, greenNoise: 6,
                  punctaPerCell: 150, minSpotDistance: 4, amplitudeMin: 60, amplitudeMax: 450, greenRichCap: 200,
                  punctumScale: 1.7,
                  plateaus: ratioPlateaus + saturatedPlateaus
                      + [Real8Plateau(kind: .saturatedPlateau, red: 255, green: 30, width: 5, height: 5),
                         Real8Plateau(kind: .flatPlateau, red: 255, green: 30, width: 4, height: 4, square: (13, 4)),
                         Real8Plateau(kind: .flatPlateau, red: 255, green: 30, width: 6, height: 4, square: (13, 4))]),
        // Very dense puncta (hundreds per cell), saturated red and DAPI, touching cells, debris.
        Real8Spec(name: "real8-dense",
                  description: "8-bit, very dense puncta, saturated red and DAPI, touching cells, debris (0.1419 µm/px).",
                  seed: 227, width: 512, height: 512,
                  nuclei: [Real8Nucleus(cx: 110, cy: 110, a: 42, b: 36, direction: (1, 0.2), peak: 160, cellScale: 2.2),
                           Real8Nucleus(cx: 180, cy: 120, a: 40, b: 35, direction: (0.2, 1), peak: 140, cellScale: 2.2),
                           Real8Nucleus(cx: 400, cy: 110, a: 48, b: 40, direction: (1, -0.3), peak: 90, cellScale: 2.0),
                           Real8Nucleus(cx: 120, cy: 390, a: 50, b: 42, direction: (1, 0.6), peak: 100, cellScale: 2.0),
                           Real8Nucleus(cx: 380, cy: 380, a: 44, b: 38, direction: (1, 1), peak: 248, cellScale: 2.1),
                           Real8Nucleus(cx: 440, cy: 250, a: 40, b: 34, direction: (0.3, 1), peak: 70, cellScale: 2.0)],
                  debris: [Real8Debris(cx: 270, cy: 250, radius: 15, peak: 90),
                           Real8Debris(cx: 250, cy: 300, radius: 9, peak: 120),
                           Real8Debris(cx: 290, cy: 470, radius: 22, peak: 60)],
                  texture: 0.3, blueOffset: -3, blueNoise: 4, redOffset: -4, redCytoplasm: 55, redNoise: 10,
                  greenOffset: 3, greenCytoplasm: 10, greenNoise: 5, fallFloor: 0.35,
                  punctaPerCell: 480, minSpotDistance: 3, amplitudeMin: 40, amplitudeMax: 300, greenRichCap: 180,
                  punctumScale: 1.4,
                  plateaus: ratioPlateaus + saturatedPlateaus
                      + [Real8Plateau(kind: .flatPlateau, red: 255, green: 25, width: 4, height: 4, square: (0, 3))]),
        // A clump of five 17–21 µm nuclei, 48 µm across (> the 40 µm maximum: only declumping keeps them), whose DAPI
        // saturates far beyond the cores (peaks 360–400), so the contact zones — where CellProfiler's intensity
        // watershed draws the dividing lines — are flat 255 plateaus; a mirror-symmetric, untextured pair of
        // saturated nuclei touching at x = 350 (an exact watershed tie between the two seeds); one ordinary nucleus.
        Real8Spec(name: "real8-clump",
                  description: "8-bit, a >40 µm clump of five nuclei saturated where they meet, a mirror-symmetric saturated pair (0.1419 µm/px).",
                  seed: 229, width: 768, height: 768,
                  nuclei: [Real8Nucleus(cx: 384, cy: 330, a: 72, b: 62, direction: (1, 0.2), peak: 400, cellScale: 1.75),
                           Real8Nucleus(cx: 490, cy: 300, a: 66, b: 58, direction: (0.3, 1), peak: 380, cellScale: 1.75),
                           Real8Nucleus(cx: 285, cy: 355, a: 70, b: 60, direction: (1, -0.3), peak: 360, cellScale: 1.75),
                           Real8Nucleus(cx: 420, cy: 435, a: 64, b: 56, direction: (1, 0.8), peak: 390, cellScale: 1.75),
                           Real8Nucleus(cx: 360, cy: 225, a: 62, b: 54, direction: (1, 0.1), peak: 370, cellScale: 1.75),
                           Real8Nucleus(cx: 300, cy: 660, a: 56, b: 48, direction: (1, 0), peak: 420, cellScale: 1.5,
                                        textured: false),
                           Real8Nucleus(cx: 400, cy: 660, a: 56, b: 48, direction: (1, 0), peak: 420, cellScale: 1.5,
                                        textured: false),
                           Real8Nucleus(cx: 640, cy: 640, a: 50, b: 44, direction: (1, 0.4), peak: 150, cellScale: 1.6)],
                  debris: [Real8Debris(cx: 120, cy: 120, radius: 12, peak: 200),
                           Real8Debris(cx: 660, cy: 110, radius: 20, peak: 140)],
                  texture: 0.35, blueOffset: -2, blueNoise: 6, redOffset: 13, redCytoplasm: 60, redNoise: 18,
                  greenOffset: 3.5, greenCytoplasm: 14, greenNoise: 6,
                  punctaPerCell: 150, minSpotDistance: 4, amplitudeMin: 60, amplitudeMax: 450, greenRichCap: 200,
                  punctumScale: 1.7,
                  plateaus: ratioPlateaus + saturatedPlateaus),
    ]

    static func makeReal8(_ spec: Real8Spec) -> Output {
        let width = spec.width, height = spec.height, n = width * height
        var rng = SplitMix64(seed: spec.seed)
        func smooth(_ d: Double, _ w: Double) -> Double {
            let s = min(max(0.5 - d / (2 * w), 0), 1)
            return s * s * (3 - 2 * s)
        }
        // Nuclear texture: value noise on a 14 px grid, bilinear.
        let grid = 14, gw = width / grid + 2, gh = height / grid + 2
        var lattice = [Double](repeating: 0, count: gw * gh)
        for i in 0..<lattice.count { lattice[i] = rng.uniform() }
        func texture(_ x: Double, _ y: Double) -> Double {
            let fx = x / Double(grid), fy = y / Double(grid)
            let ix = Int(fx.rounded(.down)), iy = Int(fy.rounded(.down))
            let tx = fx - Double(ix), ty = fy - Double(iy)
            let a = lattice[iy * gw + ix] * (1 - tx) + lattice[iy * gw + ix + 1] * tx
            let b = lattice[(iy + 1) * gw + ix] * (1 - tx) + lattice[(iy + 1) * gw + ix + 1] * tx
            return a * (1 - ty) + b * ty
        }
        let frames: [(c: Double, s: Double)] = spec.nuclei.map { c in
            let len = (c.direction.0 * c.direction.0 + c.direction.1 * c.direction.1).squareRoot()
            return (c.direction.0 / len, c.direction.1 / len)
        }
        var blue = [Double](repeating: 0, count: n)
        var red = [Double](repeating: 0, count: n)
        var green = [Double](repeating: 0, count: n)
        var cellOwner = [Int32](repeating: 0, count: n)
        var cellRadius = [Double](repeating: 0, count: n)
        var nucleusRadius = [Double](repeating: 0, count: n)
        for py in 0..<height {
            for px in 0..<width {
                let x = Double(px) + 0.5, y = Double(py) + 0.5
                var dapi = 0.0
                var rMin = Double.infinity, rSecond = Double.infinity, owner = -1, ownerRn = 0.0
                let tex = 1 - spec.texture / 2 + spec.texture * texture(x, y)
                for (k, c) in spec.nuclei.enumerated() {
                    let (cs, sn) = frames[k]
                    let u = (x - c.cx) * cs + (y - c.cy) * sn
                    let v = -(x - c.cx) * sn + (y - c.cy) * cs
                    let rn = ((u / c.a) * (u / c.a) + (v / c.b) * (v / c.b)).squareRoot()
                    let clamped = min(rn, 1)
                    let value = c.peak * (1 - 0.3 * clamped * clamped) * smooth((rn - 1) * min(c.a, c.b), 4) * (c.textured ? tex : 1)
                    if value > dapi { dapi = value }
                    let ca = c.a * c.cellScale, cb = c.b * c.cellScale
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
                for d in spec.debris {
                    let r = ((x - d.cx) * (x - d.cx) + (y - d.cy) * (y - d.cy)).squareRoot()
                    let value = d.peak * smooth(r - d.radius, 1.5)
                    if value > dapi { dapi = value }
                }
                let i = py * width + px
                let c = spec.nuclei[owner]
                if rMin <= 1 { cellOwner[i] = Int32(owner + 1) }
                cellRadius[i] = rMin
                nucleusRadius[i] = ownerRn
                let radius = min(c.a, c.b) * c.cellScale
                let edge = smooth((rMin - 1) * radius, 15)
                let t = max(ownerRn - 1, 0) * spec.falloff
                let fall = spec.fallFloor + (1 - spec.fallFloor) / (1 + t + t * t / 2)
                let z = (rSecond - rMin) * radius / 3
                let seam = 1 - 0.85 / (1 + z * z + z * z * z * z / 2)
                let cyto = fall * edge * seam
                blue[i] = spec.blueOffset + dapi
                red[i] = spec.redOffset + spec.redCytoplasm * cyto
                green[i] = spec.greenOffset + spec.greenCytoplasm * cyto
            }
        }

        // Engineered plateaus first (mid-cytoplasm), then the random puncta.
        var engineered: [EngineeredSpot] = []
        var taken = [Bool](repeating: false, count: n)   // pixels too close to a planted punctum
        func mark(_ x: Int, _ y: Int, _ r: Double) {
            let ri = Int(r.rounded(.up))
            for yy in max(y - ri, 0)...min(y + ri, height - 1) {
                for xx in max(x - ri, 0)...min(x + ri, width - 1)
                where Double((xx - x) * (xx - x) + (yy - y) * (yy - y)) < r * r {
                    taken[yy * width + xx] = true
                }
            }
        }
        // Pixels a plateau overwrites: the plateau, or for a flat one its whole symmetric square; ≥ 6 px apart.
        var footprints: [(x0: Int, y0: Int, x1: Int, y1: Int)] = []
        func footprint(_ p: Real8Plateau, _ x: Int, _ y: Int) -> (x0: Int, y0: Int, x1: Int, y1: Int) {
            p.square == nil ? (x - p.width / 2, y - p.height / 2, x + p.width / 2 + 1, y + p.height / 2 + 1)
                : (x - 18, y - 18, x + p.width + 18, y + p.height + 18)
        }
        for cell in 1...Int32(spec.nuclei.count) {
            var mid: [Int] = []
            for i in 0..<n where cellOwner[i] == cell && nucleusRadius[i] > 1.3 && cellRadius[i] < 0.8 {
                let x = i % width, y = i / width
                if x >= 6 && y >= 6 && x < width - 6 && y < height - 6 { mid.append(i) }
            }
            guard !mid.isEmpty else { continue }
            for (index, plateau) in spec.plateaus.enumerated() {
                var attempts = 0
                while attempts < 400 {
                    attempts += 1
                    let i = mid[Int(rng.uniform() * Double(mid.count))]
                    let (x, y) = plateau.square == nil ? (i % width, i / width)   // centre
                        : (i % width - plateau.width / 2, i / width - plateau.height / 2)   // top left
                    let box = footprint(plateau, x, y)
                    guard box.x0 >= 0, box.y0 >= 0, box.x1 <= width, box.y1 <= height,
                          footprints.allSatisfy({ box.x1 + 6 <= $0.x0 || $0.x1 + 6 <= box.x0
                                                  || box.y1 + 6 <= $0.y0 || $0.y1 + 6 <= box.y0 })
                    else { continue }
                    footprints.append(box)
                    engineered.append(EngineeredSpot(x: x, y: y, cell: Int(cell), kind: plateau.kind, index: index,
                                                     red: plateau.red, green: plateau.green))
                    // Random puncta keep ≥ 8 px away from every plateau's footprint.
                    for yy in max(box.y0 - 8, 0)..<min(box.y1 + 8, height) {
                        for xx in max(box.x0 - 8, 0)..<min(box.x1 + 8, width) { taken[yy * width + xx] = true }
                    }
                    break
                }
            }
            // Random puncta: inside the cell, outside the nucleus, ≥ minSpotDistance apart.
            var candidates: [Int] = []
            for i in 0..<n where cellOwner[i] == cell && cellRadius[i] < 0.95 && nucleusRadius[i] > 1.05 {
                candidates.append(i)
            }
            guard !candidates.isEmpty else { continue }
            var count = 0, attempts = 0
            while count < spec.punctaPerCell && attempts < spec.punctaPerCell * 20 {
                attempts += 1
                let i = candidates[Int(rng.uniform() * Double(candidates.count))]
                guard !taken[i] else { continue }
                let x = i % width, y = i / width
                let u = rng.uniform()
                var amplitude = spec.amplitudeMin + (spec.amplitudeMax - spec.amplitudeMin) * u * u * u
                let kind = rng.uniform()
                let ratio: Double
                if kind < 0.8 {
                    ratio = 0.04 + 0.1 * rng.uniform()           // red-only, dim green (G/R ≈ 0.1)
                } else if kind < 0.95 {
                    ratio = 0.42 + 0.16 * rng.uniform()          // straddling R = 2·G
                    amplitude = min(amplitude, spec.greenRichCap)
                } else {
                    ratio = 0.6 + 0.3 * rng.uniform()            // yellow
                    amplitude = min(amplitude, spec.greenRichCap)
                }
                let s2 = spec.punctumScale * spec.punctumScale, window = 8
                for yy in max(y - window, 0)...min(y + window, height - 1) {
                    for xx in max(x - window, 0)...min(x + window, width - 1) {
                        let d2 = Double((xx - x) * (xx - x) + (yy - y) * (yy - y))
                        let q = 1 + d2 / s2
                        red[yy * width + xx] += amplitude / (q * q)
                        green[yy * width + xx] += amplitude * ratio / (q * q)
                    }
                }
                mark(x, y, spec.minSpotDistance)
                count += 1
            }
        }

        func finish(_ a: [Double], _ amplitude: Double) -> [UInt16] {
            a.map { v in
                let noise = (rng.uniform() + rng.uniform() + rng.uniform() + rng.uniform() - 2) * amplitude
                return UInt16(min(max((v + noise + 0.5).rounded(.down), 0), 255))
            }
        }
        var redOut = finish(red, spec.redNoise), greenOut = finish(green, spec.greenNoise)
        let blueOut = finish(blue, spec.blueNoise)
        for s in engineered {
            let plateau = spec.plateaus[s.index]
            if let square = plateau.square {
                for y in (s.y - 18)..<(s.y + plateau.height + 18) {
                    for x in (s.x - 18)..<(s.x + plateau.width + 18) {
                        redOut[y * width + x] = square.red
                        greenOut[y * width + x] = square.green
                    }
                }
                for y in s.y..<(s.y + plateau.height) {
                    for x in s.x..<(s.x + plateau.width) {
                        redOut[y * width + x] = s.red
                        greenOut[y * width + x] = s.green
                    }
                }
            } else {
                for y in (s.y - plateau.height / 2)...(s.y + plateau.height / 2) {
                    for x in (s.x - plateau.width / 2)...(s.x + plateau.width / 2) {
                        redOut[y * width + x] = s.red
                        greenOut[y * width + x] = s.green
                    }
                }
            }
        }

        let p = spec.puncta
        var seg = SegmentationParameters()
        seg.discardBorderNuclei = true
        let pixels = seg.nucleusDiameterPixels(pixelSizeMicrons: spec.pixelSizeMicrons)
        let manifest = FixtureManifest(
            format: FixtureManifest.formatName, name: spec.name, description: spec.description,
            width: width, height: height, pixelSizeMicrons: spec.pixelSizeMicrons,
            planes: .init(red: "red.u8", green: "green.u8", nuclei: "nuclei.u8"), cells: "cells.rle",
            punctaCells: "ground-truth",
            puncta: .init(spotSizeMicrons: p.spotSizeMicrons, peakNstd: p.peakNstd, redMinimumSD: p.redMinimumSD,
                          rThresh: p.rThresh),
            segmentation: .init(nucleusDiameterMicrons: [seg.nucleusDiameterMicrons.lowerBound,
                                                         seg.nucleusDiameterMicrons.upperBound],
                                nucleusDiameterPixels: [pixels.lowerBound, pixels.upperBound],
                                propagationLambda: seg.propagationLambda, discardBorderNuclei: seg.discardBorderNuclei),
            imagej: .init(file: "imagej.tif", greenChannel: 1, redChannel: 2, nucleiChannel: 3),
            cellprofiler: .init(folder: "cellprofiler", nuclei: "dapi.tif", red: "rfp.tif", green: "gfp.tif"),
            bitDepth: 8)
        return Output(manifest: manifest, red: redOut, green: greenOut, nuclei: blueOut, cellLabels: cellOwner,
                      engineered: engineered)
    }

    /// Summary statistics of an 8-bit fixture (printed by `generate`, compared in the README with the measured ones).
    static func real8Statistics(_ out: Output) -> String {
        let top: UInt16 = out.manifest.name.hasPrefix("real12") ? 4095 : 255
        func percentile(_ v: [UInt16], _ q: Double) -> UInt16 {
            let s = v.sorted()
            return s[min(Int((q * Double(s.count - 1)).rounded()), s.count - 1)]
        }
        func describe(_ name: String, _ v: [UInt16]) -> String {
            let p = [0.5, 0.9, 0.99, 0.999].map { String(percentile(v, $0)) }.joined(separator: "/")
            return "\(name) p50/p90/p99/p99.9 \(p), max \(v.max() ?? 0), saturated (\(top)) \(v.filter { $0 == top }.count)"
        }
        return [describe("red", out.red), describe("green", out.green), describe("blue", out.nuclei)]
            .joined(separator: "; ")
    }
}

extension FixtureGenerator {
    /// `real12-clump`: `real8-clump` as 12-bit data in 16-bit samples (Leica 12-bit acquisitions are stored that
    /// way): every sample v → round(v · 4095 / 255), so saturation sits at 4095, and CellProfiler (Bio-Formats
    /// uint16) divides by 65535 — the saturated plateaus are 4095/65535 in float32, not 1.0. The manifest says
    /// `"bitDepth": 16` explicitly (which also marks the ImageJ TIFF as not committed).
    static func makeReal12(fromClump clump: Output) -> Output {
        func widen(_ v: UInt16) -> UInt16 { UInt16((UInt32(v) * 4095 + 127) / 255) }
        var m = clump.manifest
        m.name = "real12-clump"
        m.description = "12-bit data in 16-bit samples (saturation at 4095): real8-clump rescaled (0.1419 µm/px)."
        m.planes = .init(red: "red.u16", green: "green.u16", nuclei: "nuclei.u16")
        m.bitDepth = 16
        let engineered = clump.engineered.map { s -> EngineeredSpot in
            var t = s
            t.red = widen(s.red)
            t.green = widen(s.green)
            return t
        }
        return Output(manifest: m, red: clump.red.map(widen), green: clump.green.map(widen),
                      nuclei: clump.nuclei.map(widen), cellLabels: clump.cellLabels, engineered: engineered)
    }
}
