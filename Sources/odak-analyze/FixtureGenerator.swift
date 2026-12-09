import Foundation
import LIFAnalysis

/// The synthetic 16-bit validation fixtures (the 8-bit "real-like" ones are in `Real8Fixtures.swift`) (owner decision: synthetic only). Built from the ideas of the test target's
/// `SyntheticCells` (nuclei, cytoplasm falling off away from the nucleus, dark seams between touching cells) and
/// `SyntheticLC3` (Moffat-profile puncta with red-only / yellow ratios), copied here because test code is not
/// importable from an executable. Only +, −, ×, ÷ and sqrt are used, and samples are rounded to UInt16, so the
/// files are bit-identical on every platform.
enum FixtureGenerator {
    struct CellSpec: Sendable {
        var cx: Double
        var cy: Double
        var a: Double
        var b: Double
        var direction: (Double, Double) = (1, 0)
        var cellScale: Double = 2.0
        /// Normalised radius of a dark hole in the nucleus (0 = none): exercises hole filling.
        var hole: Double = 0
        /// Puncta in this cell (nil = the fixture's `punctaPerCell`).
        var puncta: Int? = nil
        /// Scale of this cell's cytoplasm (1 = the fixture's level).
        var cytoplasm: Double = 1
    }

    /// How puncta are planted: random Moffat puncta only, or in addition engineered 3×3 plateaus (exact R and G at
    /// the maximum after the 3×3 median) at the ROI edge, at class boundaries and below redMinimum.
    enum SpotPlan: Sendable {
        case random
        /// Per cell one plateau with R = 2·G exactly (with rThresh = 2 − 1 ulp: R > G·rThresh by one ulp).
        case randomPlusRatioTies
        /// Edge and tie cases (see `engineeredSpots`).
        case edges
    }

    /// Kinds of planted puncta, cycled per cell.
    enum PunctumKind: CaseIterable, Sendable {
        case redOnly     // G ≪ R
        case yellow      // G ≈ R
        case ratioEdge   // R/G close to rThresh = 2
        case dim         // faint red: tends to fall below redMinimum (black) or not be detected
    }

    struct Spec: Sendable {
        var name: String
        var description: String
        var seed: UInt64
        var width: Int
        var height: Int
        var pixelSizeMicrons: Double
        var cells: [CellSpec]
        var punctaPerCell: Int
        var minSpotDistance: Double
        /// Raw-unit scale of the scene (SyntheticCells levels are ~0…212).
        var intensity: Double
        /// Peak amplitude of a red punctum, raw units.
        var punctumAmplitude: Double
        /// Moffat scale s of a punctum, px.
        var punctumScale: Double
        /// Approximately Gaussian noise (sum of four uniforms), SD-like amplitude in raw units.
        var noise: Double
        /// auto-QC parameters for this fixture (two fixtures use non-default values, which also exercises the
        /// macro's number → text conversion of σ and the prominence).
        var puncta: PunctaParameters
        /// Cytoplasm profile: red = (5 + cytoRed·c)·intensity, green = (4 + cytoGreen·c)·intensity, c = 150·fall·edge·seam,
        /// fall = fallFloor + (1 − fallFloor) / (1 + t + t²/2), t = (r − 1)·falloff (r: radius in nucleus units).
        var cytoRed = 0.5
        var cytoGreen = 0.35
        var falloff = 0.9
        var fallFloor = 0.45
        var plan: SpotPlan = .random
        /// "ground-truth": the macro and Odak get `cells.rle`; "segmentation": the end-to-end chain — Fiji gets
        /// CellProfiler's cells from the same workflow run, Odak uses its own segmentation.
        var punctaCells = "ground-truth"
    }

    static let specs: [Spec] = [
        Spec(name: "sparse", description: "Four well separated cells, few bright puncta, low noise (0.5 µm/px).",
             seed: 11, width: 192, height: 192, pixelSizeMicrons: 0.5,
             cells: [CellSpec(cx: 50, cy: 52, a: 13, b: 10, direction: (1, 0.3), cellScale: 2.0),
                     CellSpec(cx: 142, cy: 48, a: 12, b: 10, direction: (0.2, 1), cellScale: 2.0),
                     CellSpec(cx: 48, cy: 142, a: 14, b: 11, direction: (1, -0.4), cellScale: 1.9),
                     CellSpec(cx: 140, cy: 140, a: 12, b: 11, direction: (1, 1), cellScale: 2.1)],
             punctaPerCell: 5, minSpotDistance: 9, intensity: 12, punctumAmplitude: 2200, punctumScale: 1.6,
             noise: 6, puncta: PunctaParameters(spotSizeMicrons: 0.5)),
        Spec(name: "dense", description: "Nine cells on a jittered grid, many close puncta (0.5 µm/px).",
             seed: 23, width: 192, height: 192, pixelSizeMicrons: 0.5,
             cells: [CellSpec(cx: 34, cy: 33, a: 12, b: 9, direction: (1, 0.2), cellScale: 2.1),
                     CellSpec(cx: 96, cy: 30, a: 11, b: 10, direction: (0.3, 1), cellScale: 2.2),
                     CellSpec(cx: 158, cy: 35, a: 12, b: 9, direction: (1, -0.5), cellScale: 2.0),
                     CellSpec(cx: 31, cy: 97, a: 11, b: 9, direction: (0.6, 1), cellScale: 2.2),
                     CellSpec(cx: 95, cy: 95, a: 13, b: 10, direction: (1, 0.1), cellScale: 2.1),
                     CellSpec(cx: 160, cy: 98, a: 11, b: 9, direction: (1, 0.9), cellScale: 2.2),
                     CellSpec(cx: 35, cy: 160, a: 12, b: 10, direction: (1, -0.2), cellScale: 2.0),
                     CellSpec(cx: 97, cy: 158, a: 12, b: 9, direction: (0.1, 1), cellScale: 2.1),
                     CellSpec(cx: 158, cy: 160, a: 11, b: 10, direction: (1, 0.7), cellScale: 2.2)],
             punctaPerCell: 14, minSpotDistance: 5, intensity: 12, punctumAmplitude: 1800, punctumScale: 1.4,
             noise: 8,
             puncta: PunctaParameters(spotSizeMicrons: 0.45, peakNstd: 1.5, redMinimumSD: 1.5, rThresh: 1.8)),
        Spec(name: "touching", description: "Touching nuclei and cells, nuclei crossing the left and bottom borders (0.5 µm/px).",
             seed: 37, width: 192, height: 192, pixelSizeMicrons: 0.5,
             cells: [CellSpec(cx: 62, cy: 62, a: 14, b: 10, direction: (1, 0), cellScale: 2.0),
                     CellSpec(cx: 87, cy: 66, a: 12, b: 10, direction: (12, 5), cellScale: 2.0),
                     CellSpec(cx: 145, cy: 70, a: 13, b: 11, direction: (5, 12), cellScale: 1.9),
                     CellSpec(cx: 8, cy: 130, a: 13, b: 10, direction: (1, 0.2), cellScale: 2.0),
                     CellSpec(cx: 70, cy: 140, a: 14, b: 10, direction: (-5, 12), cellScale: 1.9),
                     CellSpec(cx: 135, cy: 150, a: 13, b: 11, direction: (12, 7), cellScale: 2.0),
                     CellSpec(cx: 160, cy: 186, a: 12, b: 10, direction: (8, 9), cellScale: 1.9)],
             punctaPerCell: 7, minSpotDistance: 7, intensity: 12, punctumAmplitude: 2000, punctumScale: 1.5,
             noise: 7, puncta: PunctaParameters(spotSizeMicrons: 0.5)),
        Spec(name: "dimnoisy", description: "Dim, noisy, small cells at 1 µm/px (full-resolution maxima path for nuclei).",
             seed: 53, width: 192, height: 192, pixelSizeMicrons: 1.0,
             cells: (0..<16).map { k in
                 let col = Double(k % 4), row = Double(k / 4)
                 let jx = Double((k * 7) % 5) - 2, jy = Double((k * 3) % 5) - 2
                 return CellSpec(cx: 26 + col * 46 + jx, cy: 26 + row * 46 + jy, a: 7 + Double(k % 3) * 0.5,
                                 b: 5.5 + Double(k % 2) * 0.5, direction: (1, Double(k % 5) * 0.3 - 0.6),
                                 cellScale: 2.0 + Double(k % 4) * 0.1)
             },
             punctaPerCell: 4, minSpotDistance: 5, intensity: 4, punctumAmplitude: 700, punctumScale: 1.3,
             noise: 9,
             puncta: PunctaParameters(spotSizeMicrons: 1.0, peakNstd: 2.5, redMinimumSD: 1.75, rThresh: 2)),
        // Six touching nuclei pairs in rows (declumping, propagation between neighbours), a nucleus with a hole, one too
        // small and one too large for the 8–40 µm range, nuclei crossing the left and right borders; rThresh one ulp
        // below 2 with an R = 2·G plateau per cell (R > G·rThresh by one ulp).
        Spec(name: "packed", description: "Rows of touching nuclei and cells, a ring nucleus, size-filtered nuclei, border nuclei (0.5 µm/px).",
             seed: 71, width: 224, height: 224, pixelSizeMicrons: 0.5,
             cells: [CellSpec(cx: 20, cy: 35, a: 12, b: 10, direction: (1, 0.1), cellScale: 1.6),
                     CellSpec(cx: 44, cy: 36, a: 12, b: 10, direction: (1, -0.1), cellScale: 1.6),
                     CellSpec(cx: 68, cy: 34, a: 12, b: 11, direction: (1, 0.2), cellScale: 1.6),
                     CellSpec(cx: 92, cy: 36, a: 12, b: 10, direction: (1, 0), cellScale: 1.6),
                     CellSpec(cx: 216, cy: 36, a: 13, b: 10, direction: (1, 0.2), cellScale: 1.6),
                     CellSpec(cx: 4, cy: 98, a: 12, b: 10, direction: (0.2, 1), cellScale: 1.6),
                     CellSpec(cx: 58, cy: 96, a: 14, b: 12, direction: (1, 0.3), cellScale: 1.6, hole: 0.45),
                     CellSpec(cx: 112, cy: 96, a: 12, b: 10, direction: (1, 0.1), cellScale: 1.6),
                     CellSpec(cx: 136, cy: 97, a: 12, b: 10, direction: (1, -0.2), cellScale: 1.6),
                     CellSpec(cx: 160, cy: 95, a: 12, b: 11, direction: (1, 0), cellScale: 1.6),
                     CellSpec(cx: 30, cy: 160, a: 12, b: 10, direction: (1, 0.2), cellScale: 1.6),
                     CellSpec(cx: 54, cy: 161, a: 12, b: 10, direction: (1, 0), cellScale: 1.6),
                     CellSpec(cx: 96, cy: 170, a: 4.5, b: 4.5, direction: (1, 0), cellScale: 3.0),
                     CellSpec(cx: 172, cy: 172, a: 44, b: 44, direction: (1, 0), cellScale: 1.15)],
             punctaPerCell: 3, minSpotDistance: 7, intensity: 12, punctumAmplitude: 2000, punctumScale: 1.5,
             noise: 7, puncta: PunctaParameters(spotSizeMicrons: 0.5, rThresh: 1.9999999999999998),
             plan: .randomPlusRatioTies),
        // Engineered plateaus: maxima on / 1 px inside / 1 px outside an ROI edge, on both sides of the boundary between
        // touching cells, R − G·rThresh ∈ {+1 ulp, −1, +1 − 1 ulp…} (rThresh one ulp above 2: R = 2·G is 1 ulp below),
        // R = ⌊redMinimum⌋ and ⌈redMinimum⌉, ≥ 20 black spots; cell 3 has no puncta and a dim cytoplasm (zero maxima);
        // cell 6 crosses the right border. Darker outer cytoplasm so black spots are still maxima.
        Spec(name: "edges", description: "Engineered maxima at ROI edges, class-boundary values, black spots, a cell without maxima (0.5 µm/px).",
             seed: 89, width: 192, height: 192, pixelSizeMicrons: 0.5,
             cells: [CellSpec(cx: 45, cy: 50, a: 12, b: 10, direction: (1, 0.2), cellScale: 2.0),
                     CellSpec(cx: 93, cy: 52, a: 12, b: 10, direction: (1, -0.2), cellScale: 2.2),
                     CellSpec(cx: 158, cy: 45, a: 11, b: 9, direction: (1, 0.4), cellScale: 2.0, puncta: 0, cytoplasm: 0.15),
                     CellSpec(cx: 48, cy: 140, a: 13, b: 10, direction: (1, 0.1), cellScale: 2.0),
                     CellSpec(cx: 100, cy: 146, a: 12, b: 10, direction: (1, -0.3), cellScale: 2.1),
                     CellSpec(cx: 178, cy: 138, a: 12, b: 10, direction: (0.3, 1), cellScale: 2.0)],
             punctaPerCell: 0, minSpotDistance: 7, intensity: 12, punctumAmplitude: 2000, punctumScale: 1.5,
             noise: 6, puncta: PunctaParameters(spotSizeMicrons: 0.5, rThresh: 2.0000000000000004),
             cytoRed: 0.8, cytoGreen: 0.5, falloff: 2.0, fallFloor: 0.15, plan: .edges),
        // A realistic Leica SP8 40× pixel (145.45 µm / 1024 px) with the macro's default parameters (spotSize 0.1 µm,
        // σ₁ ≈ 0.704 px); nucleus range 56–282 px (lower-resolution maxima factor 10/56).
        Spec(name: "sp8", description: "Realistic SP8 pixel size 0.142045… µm, macro defaults (spotSize 0.1 µm).",
             seed: 97, width: 320, height: 320, pixelSizeMicrons: 0.14204545454545456,
             cells: [CellSpec(cx: 82, cy: 84, a: 38, b: 31, direction: (1, 0.3), cellScale: 1.55),
                     CellSpec(cx: 238, cy: 80, a: 36, b: 32, direction: (0.4, 1), cellScale: 1.55),
                     CellSpec(cx: 84, cy: 238, a: 40, b: 30, direction: (1, -0.2), cellScale: 1.5),
                     CellSpec(cx: 236, cy: 236, a: 37, b: 33, direction: (1, 1), cellScale: 1.55)],
             punctaPerCell: 20, minSpotDistance: 6, intensity: 12, punctumAmplitude: 2000, punctumScale: 1.0,
             noise: 6, puncta: PunctaParameters()),
        // End to end: the macro gets CellProfiler's cells from the same workflow run, Odak uses its own segmentation.
        Spec(name: "chain", description: "End-to-end: puncta counted in segmented cells (Fiji: CellProfiler's; Odak: its own) (0.5 µm/px).",
             seed: 101, width: 192, height: 192, pixelSizeMicrons: 0.5,
             cells: [CellSpec(cx: 48, cy: 50, a: 13, b: 10, direction: (1, 0.2), cellScale: 2.0),
                     CellSpec(cx: 96, cy: 56, a: 12, b: 10, direction: (12, 5), cellScale: 2.0),
                     CellSpec(cx: 152, cy: 48, a: 12, b: 11, direction: (0.3, 1), cellScale: 2.0),
                     CellSpec(cx: 50, cy: 140, a: 13, b: 11, direction: (1, -0.3), cellScale: 1.9),
                     CellSpec(cx: 100, cy: 142, a: 12, b: 10, direction: (1, 0.4), cellScale: 2.0),
                     CellSpec(cx: 150, cy: 145, a: 12, b: 10, direction: (1, 0), cellScale: 2.0)],
             punctaPerCell: 6, minSpotDistance: 8, intensity: 12, punctumAmplitude: 2000, punctumScale: 1.5,
             noise: 6, puncta: PunctaParameters(spotSizeMicrons: 0.5), punctaCells: "segmentation"),
    ]

    struct Output {
        let manifest: FixtureManifest
        let red: [UInt16]
        let green: [UInt16]
        let nuclei: [UInt16]
        let cellLabels: [Int32]
        let engineered: [EngineeredSpot]
    }

    static func make(_ spec: Spec) throws -> Output {
        let width = spec.width, height = spec.height, n = width * height
        var dapi = [Double](repeating: 0, count: n)
        var red = [Double](repeating: 0, count: n)
        var green = [Double](repeating: 0, count: n)
        var cellOwner = [Int32](repeating: 0, count: n)
        var cellRadius = [Double](repeating: 0, count: n)   // normalised radius in the owning cell (1 = edge)
        let frames: [(c: Double, s: Double)] = spec.cells.map { c in
            let len = (c.direction.0 * c.direction.0 + c.direction.1 * c.direction.1).squareRoot()
            return len > 0 ? (c.direction.0 / len, c.direction.1 / len) : (1, 0)
        }
        let extents = spec.cells.map { max($0.a, $0.b) * $0.cellScale * 1.6 + 4 }
        func smooth(_ d: Double, _ w: Double) -> Double {
            let s = min(max(0.5 - d / (2 * w), 0), 1)
            return s * s * (3 - 2 * s)
        }
        // Scene (SyntheticCells.make): nuclei, cytoplasm with fall-off and seams, ground-truth cell owner.
        for py in 0..<height {
            for px in 0..<width {
                let x = Double(px) + 0.5, y = Double(py) + 0.5
                var nucleusMax = 0.0
                var rMin = Double.infinity, rSecond = Double.infinity, owner = -1, ownerRn = 0.0
                for (k, c) in spec.cells.enumerated() {
                    if abs(x - c.cx) > extents[k] || abs(y - c.cy) > extents[k] { continue }
                    let (cs, sn) = frames[k]
                    let u = (x - c.cx) * cs + (y - c.cy) * sn
                    let v = -(x - c.cx) * sn + (y - c.cy) * cs
                    let rn = ((u / c.a) * (u / c.a) + (v / c.b) * (v / c.b)).squareRoot()
                    let clamped = min(rn, 1)
                    var value = 200 * (1 - 0.25 * clamped * clamped) * smooth((rn - 1) * min(c.a, c.b), 1.5)
                    if c.hole > 0 { value *= 1 - smooth((rn - c.hole) * min(c.a, c.b), 1.5) }
                    if value > nucleusMax { nucleusMax = value }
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
                let i = py * width + px
                var cyto = 0.0
                if owner >= 0 {
                    if rMin <= 1 { cellOwner[i] = Int32(owner + 1) }
                    cellRadius[i] = rMin
                    let c = spec.cells[owner]
                    let radius = min(c.a, c.b) * c.cellScale
                    let edge = smooth((rMin - 1) * radius, 6)
                    let t = max(ownerRn - 1, 0) * spec.falloff
                    let fall = spec.fallFloor + (1 - spec.fallFloor) / (1 + t + t * t / 2)
                    var seam = 1.0
                    if rSecond.isFinite {
                        let z = (rSecond - rMin) * radius / 1.2
                        seam = 1 - 0.85 / (1 + z * z + z * z * z * z / 2)
                    }
                    cyto = 150 * fall * edge * seam * c.cytoplasm
                }
                dapi[i] = (12 + nucleusMax) * spec.intensity
                // Diffuse cytoplasm at about half the puncta's contrast, with soft edges (6 px): sharp, bright cell
                // edges would make a DoG ridge around every cell that joins all its puncta into one maximum.
                red[i] = (5 + spec.cytoRed * cyto) * spec.intensity
                green[i] = (4 + spec.cytoGreen * cyto) * spec.intensity
            }
        }

        // Puncta inside the ground-truth cells (≥ 3 px from the cell edge, ≥ minSpotDistance apart).
        var rng = SplitMix64(seed: spec.seed)
        var placed: [(x: Int, y: Int)] = []
        let kinds = PunctumKind.allCases
        for cell in 1...Int32(spec.cells.count) {
            var pixels: [Int] = []
            for i in 0..<n where cellOwner[i] == cell {
                let x = i % width, y = i / width
                var interior = true
                for dy in -3...3 where interior {
                    for dx in -3...3 where dx * dx + dy * dy <= 9 {
                        let xx = x + dx, yy = y + dy
                        if xx < 0 || yy < 0 || xx >= width || yy >= height || cellOwner[yy * width + xx] != cell {
                            interior = false
                            break
                        }
                    }
                }
                if interior { pixels.append(i) }
            }
            guard !pixels.isEmpty else { continue }
            var count = 0, attempts = 0
            let wanted = spec.cells[Int(cell) - 1].puncta ?? spec.punctaPerCell
            while count < wanted && attempts < 500 {
                attempts += 1
                let i = pixels[Int(rng.uniform() * Double(pixels.count))]
                let x = i % width, y = i / width
                let kind = kinds[(count + Int(cell)) % kinds.count]
                // Dim puncta go to the dimmer outer cytoplasm, where they can fall below redMinimum (black).
                if kind == .dim && cellRadius[i] < 0.6 { continue }
                let far = placed.allSatisfy { p in
                    let dx = Double(p.x - x), dy = Double(p.y - y)
                    return (dx * dx + dy * dy).squareRoot() >= spec.minSpotDistance
                }
                guard far else { continue }
                let a = spec.punctumAmplitude * (0.75 + 0.5 * rng.uniform())
                var ra = a, ga = 0.0
                switch kind {
                case .redOnly: ga = a * (0.05 + 0.2 * rng.uniform())
                case .yellow: ga = a * (0.7 + 0.6 * rng.uniform())
                case .ratioEdge: ga = a * (0.44 + 0.12 * rng.uniform())
                case .dim:
                    ra = a * 0.18
                    ga = a * 0.1 * rng.uniform()
                }
                let s2 = spec.punctumScale * spec.punctumScale, window = 9
                for yy in max(y - window, 0)...min(y + window, height - 1) {
                    for xx in max(x - window, 0)...min(x + window, width - 1) {
                        let d2 = Double((xx - x) * (xx - x) + (yy - y) * (yy - y))
                        let q = 1 + d2 / s2
                        red[yy * width + xx] += ra / (q * q)
                        green[yy * width + xx] += ga / (q * q)
                    }
                }
                placed.append((x, y))
                count += 1
            }
        }

        func finish(_ a: [Double]) -> [UInt16] {
            a.map { v in
                let noise = (rng.uniform() + rng.uniform() + rng.uniform() + rng.uniform() - 2) * spec.noise
                return UInt16(min(max((v + noise + 0.5).rounded(.down), 0), 65535))
            }
        }
        var redOut = finish(red), greenOut = finish(green)
        let dapiOut = finish(dapi)
        var engineered: [EngineeredSpot] = []
        if spec.plan != .random {
            engineered = engineeredSpots(spec, owner: cellOwner, radius: cellRadius, avoid: placed, rng: &rng)
            try applyPlateaus(&engineered, spec: spec, owner: cellOwner, red: &redOut, green: &greenOut)
        }

        let p = spec.puncta
        var seg = SegmentationParameters()
        seg.discardBorderNuclei = true
        let pixels = seg.nucleusDiameterPixels(pixelSizeMicrons: spec.pixelSizeMicrons)
        let manifest = FixtureManifest(
            format: FixtureManifest.formatName, name: spec.name, description: spec.description,
            width: width, height: height, pixelSizeMicrons: spec.pixelSizeMicrons,
            planes: .init(red: "red.u16", green: "green.u16", nuclei: "nuclei.u16"), cells: "cells.rle",
            punctaCells: spec.punctaCells,
            puncta: .init(spotSizeMicrons: p.spotSizeMicrons, peakNstd: p.peakNstd, redMinimumSD: p.redMinimumSD,
                          rThresh: p.rThresh),
            segmentation: .init(nucleusDiameterMicrons: [seg.nucleusDiameterMicrons.lowerBound,
                                                         seg.nucleusDiameterMicrons.upperBound],
                                nucleusDiameterPixels: [pixels.lowerBound, pixels.upperBound],
                                propagationLambda: seg.propagationLambda, discardBorderNuclei: seg.discardBorderNuclei),
            imagej: .init(file: "imagej.tif", greenChannel: 1, redChannel: 2, nucleiChannel: 3),
            cellprofiler: .init(folder: "cellprofiler", nuclei: "dapi.tif", red: "rfp.tif", green: "gfp.tif"))
        return Output(manifest: manifest, red: redOut, green: greenOut, nuclei: dapiOut, cellLabels: cellOwner,
                      engineered: engineered)
    }

    /// Writes one fixture folder: Odak's raw format, the ImageJ hyperstack and the CellProfiler TIFFs.
    static func write(_ out: Output, to dir: URL) throws {
        let fm = FileManager.default
        let m = out.manifest
        try fm.createDirectory(at: dir.appendingPathComponent(m.cellprofiler.folder), withIntermediateDirectories: true)
        try FixtureIO.write(m.json(), to: dir.appendingPathComponent("manifest.json"))
        let bits = m.bitsPerSample
        try FixtureIO.planeData(out.red, bitDepth: bits).write(to: dir.appendingPathComponent(m.planes.red))
        try FixtureIO.planeData(out.green, bitDepth: bits).write(to: dir.appendingPathComponent(m.planes.green))
        try FixtureIO.planeData(out.nuclei, bitDepth: bits).write(to: dir.appendingPathComponent(m.planes.nuclei))
        try FixtureIO.write(FixtureIO.rle(out.cellLabels, width: m.width, height: m.height),
                            to: dir.appendingPathComponent(m.cells))
        if !out.engineered.isEmpty {
            try FixtureIO.write(engineeredCSV(out.engineered), to: dir.appendingPathComponent("engineered.csv"))
        }
        // The TIFF resolution rational is only approximate for most pixel sizes (e.g. 0.142045… µm); the driver sets
        // the exact calibration with setVoxelSize and checks it.
        // ImageJ channel order: 1 green, 2 red, 3 nuclei (the macro's defaults grnCh = 1, redCh = 2).
        try TIFFWriter.imageJHyperstack(planes: [out.green, out.red, out.nuclei], width: m.width, height: m.height,
                                        pixelSizeMicrons: m.pixelSizeMicrons, bitsPerSample: bits)
            .write(to: dir.appendingPathComponent(m.imagej.file))
        let cp = dir.appendingPathComponent(m.cellprofiler.folder)
        // CellProfiler's TIFFs are written by `generate` but not committed (identical to the raw planes).
        try TIFFWriter.plain(out.nuclei, width: m.width, height: m.height, bitsPerSample: bits).write(to: cp.appendingPathComponent(m.cellprofiler.nuclei))
        try TIFFWriter.plain(out.red, width: m.width, height: m.height, bitsPerSample: bits).write(to: cp.appendingPathComponent(m.cellprofiler.red))
        try TIFFWriter.plain(out.green, width: m.width, height: m.height, bitsPerSample: bits).write(to: cp.appendingPathComponent(m.cellprofiler.green))
    }

    /// SplitMix64 (Steele, Lea & Flood 2014), as in the test target's SyntheticLC3.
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
