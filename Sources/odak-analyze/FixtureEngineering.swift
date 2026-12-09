import LIFAnalysis

/// Engineered puncta for the edge/tie fixtures: 3×3 plateaus of constant R and G. After ImageJ's 3×3 median the
/// plateau's centre (and its four edge neighbours) keep exactly R and G, so the values the macro reads at the maximum
/// are known integers. Positions are chosen from the ground-truth cells: on / 1 px inside / 1 px outside an ROI edge,
/// on both sides of a boundary between touching cells, and in the cytoplasm for class-boundary and black spots.
/// Values that depend on redMinimum are set by iterating Odak's own detection on the image being built (they are
/// inputs only: the references then measure them independently).
extension FixtureGenerator {
    enum EngineeredKind: String, Sendable, CaseIterable {
        case onBoundary, insideBoundary, outsideBoundary
        case seamLow, seamHigh
        case black
        case ratioTie, ratioAbove, ratioBelow
        case redMinimumFloor, redMinimumCeil
        /// 8-bit fixtures: saturated plateaus (R = 255) with G = 127 (red) / 128 (yellow), a 5×5 one, and even-sized
        /// plateaus in a mirror-symmetric square (a flat DoG maximum; x, y = the plateau's top-left pixel).
        case saturatedRed, saturatedYellow, saturatedPlateau, flatPlateau
    }

    struct EngineeredSpot: Sendable {
        let x: Int
        let y: Int
        /// The ground-truth cell it was planted for (for an outside-boundary spot: the cell whose edge it sits by).
        let cell: Int
        let kind: EngineeredKind
        /// Index among the cell's spots of the same kind.
        let index: Int
        var red: UInt16
        var green: UInt16
    }

    static func engineeredSpots(_ spec: Spec, owner: [Int32], radius: [Double], avoid: [(x: Int, y: Int)],
                                rng: inout SplitMix64) -> [EngineeredSpot] {
        let width = spec.width, height = spec.height
        func own(_ x: Int, _ y: Int) -> Int32 {
            x >= 0 && y >= 0 && x < width && y < height ? owner[y * width + x] : -1
        }
        var taken = avoid
        var spots: [EngineeredSpot] = []
        func free(_ x: Int, _ y: Int) -> Bool {
            guard x >= 2, y >= 2, x < width - 2, y < height - 2 else { return false }
            return taken.allSatisfy { p in
                let dx = Double(p.x - x), dy = Double(p.y - y)
                return (dx * dx + dy * dy).squareRoot() >= 7
            }
        }
        func interior(_ x: Int, _ y: Int, _ c: Int32, _ r: Int) -> Bool {
            for dy in -r...r {
                for dx in -r...r where dx * dx + dy * dy <= r * r && own(x + dx, y + dy) != c { return false }
            }
            return true
        }
        func add(_ x: Int, _ y: Int, _ cell: Int32, _ kind: EngineeredKind, _ index: Int, _ r: UInt16, _ g: UInt16) {
            spots.append(EngineeredSpot(x: x, y: y, cell: Int(cell), kind: kind, index: index, red: r, green: g))
            taken.append((x, y))
        }
        /// Picks up to `count` candidates (deterministically, by the fixture's random sequence) that are still free.
        func pick(_ candidates: [(Int, Int)], _ count: Int, _ place: (Int, Int, Int) -> Void) {
            guard !candidates.isEmpty else { return }
            var placed = 0, attempts = 0
            while placed < count && attempts < 400 {
                attempts += 1
                let (x, y) = candidates[Int(rng.uniform() * Double(candidates.count))]
                if free(x, y) {
                    place(x, y, placed)
                    placed += 1
                }
            }
        }
        let directions = [(1, 0), (-1, 0), (0, 1), (0, -1)]
        for (k, cellSpec) in spec.cells.enumerated() {
            let c = Int32(k + 1)
            guard cellSpec.puncta != 0 else { continue }   // the zero-maxima cell gets nothing
            var mid: [(Int, Int)] = [], outer: [(Int, Int)] = []
            for y in 0..<height {
                for x in 0..<width where owner[y * width + x] == c && interior(x, y, c, 3) {
                    let r = radius[y * width + x]
                    if r >= 0.35 && r < 0.65 { mid.append((x, y)) }
                    if r >= 0.6 { outer.append((x, y)) }
                }
            }
            switch spec.plan {
            case .random:
                break
            case .randomPlusRatioTies:
                pick(mid, 1) { x, y, i in add(x, y, c, .ratioTie, i, 1600, 800) }
            case .edges:
                // ROI edge: boundary pixels facing background, with room on both sides.
                var edge: [(Int, Int, Int, Int)] = []
                for y in 0..<height {
                    for x in 0..<width where owner[y * width + x] == c {
                        for (dx, dy) in directions
                        where own(x + dx, y + dy) == 0 && own(x + 2 * dx, y + 2 * dy) == 0 && own(x + 3 * dx, y + 3 * dy) == 0
                            && own(x - dx, y - dy) == c && own(x - 2 * dx, y - 2 * dy) == c {
                            edge.append((x, y, dx, dy))
                            break
                        }
                    }
                }
                let kinds: [EngineeredKind] = [.onBoundary, .insideBoundary, .outsideBoundary]
                for (n, kind) in kinds.enumerated() {
                    var attempts = 0
                    while attempts < 400 && !edge.isEmpty {
                        attempts += 1
                        let (x, y, dx, dy) = edge[Int(rng.uniform() * Double(edge.count))]
                        let shift = kind == .onBoundary ? 0 : kind == .insideBoundary ? -1 : 1
                        let cx = x + shift * dx, cy = y + shift * dy
                        if free(cx, cy) {
                            add(cx, cy, c, kind, n, 2600, 600)
                            break
                        }
                    }
                }
                // Both sides of a boundary with a higher-numbered touching cell (each pair once).
                var seam: [(Int, Int, Int, Int, Int32)] = []
                for y in 0..<height {
                    for x in 0..<width where owner[y * width + x] == c {
                        for (dx, dy) in directions {
                            let c2 = own(x + dx, y + dy)
                            if c2 > c && own(x + 2 * dx, y + 2 * dy) == c2 && own(x + 3 * dx, y + 3 * dy) == c2
                                && own(x - dx, y - dy) == c && own(x - 2 * dx, y - 2 * dy) == c {
                                seam.append((x, y, dx, dy, c2))
                                break
                            }
                        }
                    }
                }
                var attempts = 0
                while attempts < 400 && !seam.isEmpty {
                    attempts += 1
                    let (x, y, dx, dy, c2) = seam[Int(rng.uniform() * Double(seam.count))]
                    let lx = x - 2 * dx, ly = y - 2 * dy, hx = x + 3 * dx, hy = y + 3 * dy
                    if free(lx, ly) && free(hx, hy) {
                        add(lx, ly, c, .seamLow, 0, 1400, 1000)
                        add(hx, hy, c2, .seamHigh, 0, 1700, 900)
                        break
                    }
                }
                let ratioKinds: [EngineeredKind] = [.ratioTie, .ratioAbove, .ratioBelow]
                let ratioRed: [UInt16] = [1600, 1601, 1599]
                pick(mid, 3) { x, y, i in add(x, y, c, ratioKinds[i], i, ratioRed[i], 800) }
                // Red values below are placeholders until `applyPlateaus` knows redMinimum.
                pick(outer, 5) { x, y, i in add(x, y, c, .black, i, 900, 150) }
                pick(outer, 1) { x, y, i in add(x, y, c, .redMinimumFloor, i, 900, 200) }
                pick(outer, 1) { x, y, i in add(x, y, c, .redMinimumCeil, i, 900, 200) }
            }
        }
        return spots
    }

    /// Writes the plateaus into `red` / `green`. Spots whose red value depends on their cell's redMinimum are set from
    /// Odak's detection on the image as built, repeated until the values no longer change (at most 8 rounds).
    static func applyPlateaus(_ spots: inout [EngineeredSpot], spec: Spec, owner: [Int32], red: inout [UInt16],
                              green: inout [UInt16]) throws {
        let width = spec.width, height = spec.height
        let baseRed = red, baseGreen = green
        let cells = FixtureIO.cellMasks(owner, width: width, height: height)
        func paint() {
            red = baseRed
            green = baseGreen
            for s in spots {
                for y in (s.y - 1)...(s.y + 1) {
                    for x in (s.x - 1)...(s.x + 1) where x >= 0 && y >= 0 && x < width && y < height {
                        red[y * width + x] = s.red
                        green[y * width + x] = s.green
                    }
                }
            }
        }
        paint()
        guard spots.contains(where: { $0.kind == .black || $0.kind == .redMinimumFloor || $0.kind == .redMinimumCeil })
        else { return }
        for _ in 0..<8 {
            let planeR = Image2D(width: width, height: height, pixels: red.map { Float($0) })
            let planeG = Image2D(width: width, height: height, pixels: green.map { Float($0) })
            let d = try Puncta.detect(red: planeR, green: planeG, cells: cells, pixelWidthMicrons: spec.pixelSizeMicrons,
                                      pixelHeightMicrons: spec.pixelSizeMicrons, z: 0, parameters: spec.puncta,
                                      isCancelled: { false })
            var changed = false
            for i in spots.indices {
                guard let stats = d.redStatisticsByCell[spots[i].cell] else { continue }
                let minimum = Puncta.redMinimum(stats, parameters: spec.puncta)
                let floorValue = minimum.rounded(.down), ceilValue = max(minimum.rounded(.up), floorValue + 1)
                let value: Double
                switch spots[i].kind {
                case .black: value = floorValue - 200 - 40 * Double(spots[i].index)
                case .redMinimumFloor: value = floorValue
                case .redMinimumCeil: value = ceilValue
                default: continue
                }
                let v = UInt16(min(max(value, 0), 65535))
                if v != spots[i].red {
                    spots[i].red = v
                    changed = true
                }
            }
            paint()
            if !changed { return }
        }
    }

    /// `kind,cell,x,y,red,green` per engineered spot (documentation of the fixture; not read by any tool).
    static func engineeredCSV(_ spots: [EngineeredSpot]) -> String {
        "kind,cell,x,y,red,green\n" + spots.map { "\($0.kind.rawValue),\($0.cell),\($0.x),\($0.y),\($0.red),\($0.green)\n" }.joined()
    }
}
