// Cell outlines for the overlay: marching squares on the mask sampled at pixel centres (level 0.5), so vertices
// sit on the midpoints between neighbouring pixel centres. Saddles connect foreground diagonally (objects are
// 8-connected, background 4-connected, as in CellProfiler's labelling), every vertex has exactly one incoming
// and one outgoing segment, and the segments link into closed loops.

public extension CellMask {
    /// Closed, ordered loops in pixel coordinates (pixel (x, y) spans [x, x + 1) × [y, y + 1), its centre is
    /// (x + 0.5, y + 0.5)). The last point connects back to the first (it is not repeated). Outer boundaries run
    /// clockwise on screen (y down) and holes anticlockwise; one loop per boundary, for every component and hole.
    /// Filling the loops with the even–odd rule at pixel centres gives back exactly this mask.
    var outline: [[(x: Double, y: Double)]] { SegOutline.loops(bits: bits, width: width, height: height) }
}

enum SegOutline {
    private struct Segment {
        var from: Int
        var to: Int
    }

    static func loops(bits: [Bool], width: Int, height: Int) -> [[(x: Double, y: Double)]] {
        guard width > 0, height > 0, bits.contains(true) else { return [] }
        // Vertices in doubled coordinates (2x, 2y), packed into one key.
        let keyWidth = 2 * width + 6
        @inline(__always) func key(_ x2: Int, _ y2: Int) -> Int { (y2 + 2) * keyWidth + (x2 + 2) }
        @inline(__always) func sample(_ x: Int, _ y: Int) -> Bool {
            x >= 0 && y >= 0 && x < width && y < height && bits[y * width + x]
        }

        var segments = [Segment]()
        func add(_ p: (Int, Int), _ q: (Int, Int), corner: (Int, Int), cornerIsForeground: Bool) {
            // Orient so that the foreground lies on the positive side of cross(q − p, corner − p).
            let cross = (q.0 - p.0) * (corner.1 - p.1) - (q.1 - p.1) * (corner.0 - p.0)
            let forward = (cross > 0) == cornerIsForeground
            let (s, e) = forward ? (p, q) : (q, p)
            segments.append(Segment(from: key(s.0, s.1), to: key(e.0, e.1)))
        }

        for cy in -1..<height {
            for cx in -1..<width {
                let a = sample(cx, cy), b = sample(cx + 1, cy), c = sample(cx + 1, cy + 1), d = sample(cx, cy + 1)
                if a == b && b == c && c == d { continue }
                // Corners (doubled): a top-left, b top-right, c bottom-right, d bottom-left.
                let pa = (2 * cx + 1, 2 * cy + 1), pb = (2 * cx + 3, 2 * cy + 1)
                let pc = (2 * cx + 3, 2 * cy + 3), pd = (2 * cx + 1, 2 * cy + 3)
                // Edge midpoints: top, right, bottom, left.
                let t = (2 * cx + 2, 2 * cy + 1), r = (2 * cx + 3, 2 * cy + 2)
                let bm = (2 * cx + 2, 2 * cy + 3), l = (2 * cx + 1, 2 * cy + 2)
                if a == c && b == d {
                    // Saddle: keep the foreground diagonal connected.
                    if a {
                        add(t, r, corner: pb, cornerIsForeground: b)
                        add(bm, l, corner: pd, cornerIsForeground: d)
                    } else {
                        add(l, t, corner: pa, cornerIsForeground: a)
                        add(r, bm, corner: pc, cornerIsForeground: c)
                    }
                    continue
                }
                let eTop = a != b, eRight = b != c, eBottom = c != d, eLeft = d != a
                var crossed = [(Int, Int)]()
                if eTop { crossed.append(t) }
                if eRight { crossed.append(r) }
                if eBottom { crossed.append(bm) }
                if eLeft { crossed.append(l) }
                guard crossed.count == 2 else { continue }
                let p = crossed[0], q = crossed[1]
                // The corner the segment cuts off when its edges are adjacent; for a straight cut, corner a.
                let corner: ((Int, Int), Bool)
                if eTop && eRight {
                    corner = (pb, b)
                } else if eRight && eBottom {
                    corner = (pc, c)
                } else if eBottom && eLeft {
                    corner = (pd, d)
                } else {
                    corner = (pa, a)
                }
                add(p, q, corner: corner.0, cornerIsForeground: corner.1)
            }
        }

        var next = [Int: Int]()   // vertex key → segment index starting there
        next.reserveCapacity(segments.count)
        for (k, s) in segments.enumerated() { next[s.from] = k }
        var used = [Bool](repeating: false, count: segments.count)
        var loops = [[(x: Double, y: Double)]]()
        for start in 0..<segments.count where !used[start] {
            var loop = [(x: Double, y: Double)]()
            var k = start
            while !used[k] {
                used[k] = true
                let from = segments[k].from
                loop.append((x: Double(from % keyWidth - 2) / 2, y: Double(from / keyWidth - 2) / 2))
                guard let n = next[segments[k].to] else { break }
                k = n
            }
            loops.append(loop)
        }
        return loops
    }
}
