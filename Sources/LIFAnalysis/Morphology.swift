// Morphology from centrosome 1.2.3 (BSD-3, `centrosome/cpmorphology.py` and `_cpmorphology2.pyx`), the library
// CellProfiler 4.2.8 calls: `fill_labeled_holes` (+ `fill_labeled_holes_loop`), `binary_shrink`
// (+ `index_lookup`, `prepare_for_index_lookup`, `make_table`, `pattern_of`), `strel_disk` and `is_local_maximum`.

enum SegMorphology {
    // MARK: fill_labeled_holes

    /// `centrosome.cpmorphology.fill_labeled_holes(labels, mask, size_fn)`.
    ///
    /// A background region is a hole when it cannot reach the image edge or any other non-hole region and
    /// touches exactly one non-hole object; it takes that object's label. `mask` (if given) restricts which
    /// background pixels are considered and which pixels are written. `sizeFn(area, isForeground)` returning
    /// false marks a region as "not a hole" up front (CellProfiler: holes larger than max diameter² stay).
    static func fillLabeledHoles(_ labelsIn: [Int32], width: Int, height: Int, mask: [Bool]? = nil,
                                 sizeFn: ((Int, Bool) -> Bool)? = nil) -> [Int32] {
        guard width > 0, height > 0 else { return labelsIn }
        SegProfile.mark("fh.begin")
        let n = width * height
        var background = [Bool](repeating: false, count: n)
        if let mask {
            for i in 0..<n { background[i] = labelsIn[i] == 0 && mask[i] }
        } else {
            for i in 0..<n { background[i] = labelsIn[i] == 0 }
        }
        let (blabels, bcount) = SegLabeling.label(background, width: width, height: height, eightConnected: false)
        SegProfile.mark("fh.bglabel")
        let lcount = Int(labelsIn.max() ?? 0)
        let lmax = lcount + bcount + 1
        var labels = labelsIn
        let offset = Int32(lcount + 1)
        for i in 0..<n where blabels[i] != 0 { labels[i] = blabels[i] + offset }
        var isNotHole = [Bool](repeating: false, count: lmax + 1)

        // Labels on the edge seed the to-do list (sorted, as numpy.unique returns them).
        var onEdge = [Bool](repeating: false, count: lmax + 1)
        for x in 0..<width {
            onEdge[Int(labels[x])] = true
            onEdge[Int(labels[(height - 1) * width + x])] = true
        }
        for y in 0..<height {
            onEdge[Int(labels[y * width])] = true
            onEdge[Int(labels[y * width + width - 1])] = true
        }
        var toDo = [Int]()
        for l in 1...lmax where onEdge[l] {
            isNotHole[l] = true
            toDo.append(l)
        }
        var adjacentNonHole = [Int](repeating: 0, count: lmax + 1)

        // 4-connected pairs of differing labels, symmetric, de-duplicated and sorted (i, then j) as a CSR list.
        var keys = [UInt64]()
        labels.withUnsafeBufferPointer { lab in
            for y in 0..<height {
                let row = y * width
                for x in 0..<width {
                    let a = lab[row + x]
                    if y + 1 < height {
                        let b = lab[row + width + x]
                        if a != b {
                            keys.append(UInt64(UInt32(bitPattern: a)) << 32 | UInt64(UInt32(bitPattern: b)))
                            keys.append(UInt64(UInt32(bitPattern: b)) << 32 | UInt64(UInt32(bitPattern: a)))
                        }
                    }
                    if x + 1 < width {
                        let b = lab[row + x + 1]
                        if a != b {
                            keys.append(UInt64(UInt32(bitPattern: a)) << 32 | UInt64(UInt32(bitPattern: b)))
                            keys.append(UInt64(UInt32(bitPattern: b)) << 32 | UInt64(UInt32(bitPattern: a)))
                        }
                    }
                }
            }
        }
        if !keys.isEmpty {
            keys.sort()
            SegProfile.mark("fh.keys(\(keys.count))+sort")
            var neighbours = [Int]()
            var first = [Int](repeating: 0, count: lmax + 2)
            var previous = UInt64.max
            for key in keys where key != previous {
                previous = key
                first[Int(key >> 32) + 1] += 1
                neighbours.append(Int(key & 0xFFFF_FFFF))
            }
            for k in 1..<first.count { first[k] += first[k - 1] }
            SegProfile.mark("fh.csr")

            if let sizeFn {
                var areas = [Int](repeating: 0, count: lmax + 1)
                for l in labels { areas[Int(l)] += 1 }
                for ii in 1..<areas.count where areas[ii] > 0 && !isNotHole[ii] && !sizeFn(areas[ii], ii <= lcount) {
                    isNotHole[ii] = true
                    toDo.append(ii)
                }
            }
            // fill_labeled_holes_loop, first phase: walk outward from the non-holes.
            while let ii = toDo.popLast() {
                for idx in first[ii]..<first[ii + 1] {
                    let jj = neighbours[idx]
                    guard !isNotHole[jj] else { continue }
                    if ii <= lcount {
                        // ii is an object: a region touching two different non-hole objects is not a hole.
                        if adjacentNonHole[jj] == 0 {
                            adjacentNonHole[jj] = ii
                            continue
                        } else if adjacentNonHole[jj] == ii {
                            continue
                        }
                    } else if jj > lcount {
                        continue
                    }
                    isNotHole[jj] = true
                    toDo.append(jj)
                }
            }
            // Second phase: holes nested inside holes take the label of the enclosing hole's filler.
            toDo = []
            for jj in 0..<isNotHole.count where !isNotHole[jj] && adjacentNonHole[jj] != 0 { toDo.append(jj) }
            while let ii = toDo.popLast() {
                for idx in first[ii]..<first[ii + 1] {
                    let jj = neighbours[idx]
                    if !isNotHole[jj] && adjacentNonHole[jj] == 0 {
                        adjacentNonHole[jj] = adjacentNonHole[ii]
                        toDo.append(jj)
                    }
                }
            }
        }
        var newIndexes = [Int32](repeating: 0, count: lmax + 1)
        SegProfile.mark("fh.graph")
        for k in 0...lcount { newIndexes[k] = Int32(k) }
        for k in 0...lmax where !isNotHole[k] { newIndexes[k] = Int32(adjacentNonHole[k]) }
        var out = labelsIn
        if let mask {
            for i in 0..<n where mask[i] { out[i] = newIndexes[Int(labels[i])] }
        } else {
            for i in 0..<n { out[i] = newIndexes[Int(labels[i])] }
        }
        SegProfile.mark("fh.out")
        return out
    }

    /// `fill_labeled_holes` on a binary image (CellProfiler passes the thresholded image).
    static func fillHoles(_ binary: [Bool], width: Int, height: Int, sizeFn: ((Int, Bool) -> Bool)? = nil) -> [Bool] {
        let labels = binary.map { $0 ? Int32(1) : 0 }
        return fillLabeledHoles(labels, width: width, height: height, sizeFn: sizeFn).map { $0 != 0 }
    }

    // MARK: binary_shrink

    /// `pattern_of(index)`: bit 3·i + j is the pixel at row i, column j of a 3×3 neighbourhood.
    private static func bit(_ index: Int, _ i: Int, _ j: Int) -> Bool { index & (1 << (3 * i + j)) != 0 }

    /// `make_table(value, pattern, care)`.
    private static func makeTable(_ value: Bool, _ pattern: [[Int]], _ care: [[Int]]) -> [Bool] {
        (0..<512).map { index in
            var matches = true
            for i in 0..<3 {
                for j in 0..<3 where care[i][j] != 0 && bit(index, i, j) != (pattern[i][j] != 0) { matches = false }
            }
            return matches ? value : !value
        }
    }

    /// Number of 4-connected components among the set pixels of a 3×3 pattern.
    private static func components4(_ index: Int) -> Int {
        var seen = [Bool](repeating: false, count: 9)
        var count = 0
        for start in 0..<9 where bit(index, start / 3, start % 3) && !seen[start] {
            count += 1
            var stack = [start]
            seen[start] = true
            while let p = stack.popLast() {
                let i = p / 3, j = p % 3
                for (di, dj) in [(-1, 0), (1, 0), (0, -1), (0, 1)] {
                    let a = i + di, b = j + dj
                    guard a >= 0, a < 3, b >= 0, b < 3 else { continue }
                    let q = a * 3 + b
                    if bit(index, a, b) && !seen[q] {
                        seen[q] = true
                        stack.append(q)
                    }
                }
            }
        }
        return count
    }

    /// The four tables of `binary_shrink` (upper-left/right, upper-right/bottom, lower-right/left, lower-left/top).
    static let shrinkTables: [[Bool]] = {
        var erodeTable = (0..<512).map { index in SegMorphology.bit(index, 1, 1) && SegMorphology.components4(index - 16) != 1 }
        erodeTable[511] = true
        let erode = erodeTable
        func combine(_ t1: [Bool], _ t2: [Bool]) -> [Bool] { (0..<512).map { erode[$0] || (t1[$0] && t2[$0]) } }
        let ulr = combine(SegMorphology.makeTable(false, [[0, 0, 0], [1, 1, 0], [0, 0, 0]], [[0, 0, 0], [1, 1, 1], [0, 0, 0]]),
                          SegMorphology.makeTable(false, [[1, 0, 0], [0, 1, 0], [0, 0, 0]], [[1, 0, 0], [0, 1, 1], [0, 1, 1]]))
        let urb = combine(SegMorphology.makeTable(false, [[0, 1, 0], [0, 1, 0], [0, 0, 0]], [[0, 1, 0], [0, 1, 0], [0, 1, 0]]),
                          SegMorphology.makeTable(false, [[0, 0, 1], [0, 1, 0], [0, 0, 0]], [[0, 0, 1], [1, 1, 0], [1, 1, 0]]))
        let lrl = combine(SegMorphology.makeTable(false, [[0, 0, 0], [0, 1, 1], [0, 0, 0]], [[0, 0, 0], [1, 1, 1], [0, 0, 0]]),
                          SegMorphology.makeTable(false, [[0, 0, 0], [0, 1, 0], [0, 0, 1]], [[1, 1, 0], [1, 1, 0], [0, 0, 1]]))
        let llt = combine(SegMorphology.makeTable(false, [[0, 0, 0], [0, 1, 0], [0, 1, 0]], [[0, 1, 0], [0, 1, 0], [0, 1, 0]]),
                          SegMorphology.makeTable(false, [[0, 0, 0], [0, 1, 0], [1, 0, 0]], [[0, 1, 1], [0, 1, 1], [1, 0, 0]]))
        return [ulr, urb, lrl, llt]
    }()

    /// `centrosome.cpmorphology.binary_shrink(image)`: repeatedly removes pixels until each blob of touching
    /// pixels is reduced to a single point (or a thin, topology-preserving remnant).
    static func binaryShrink(_ image: [Bool], width: Int, height: Int) -> [Bool] {
        let pw = width + 2
        var padded = [UInt8](repeating: 0, count: pw * (height + 2))
        var points = [Int]()
        for y in 0..<height {
            for x in 0..<width where image[y * width + x] {
                let p = (y + 1) * pw + x + 1
                padded[p] = 1
                points.append(p)
            }
        }
        let tables = shrinkTables
        let iterations = points.count
        var iteration = 0
        while iteration < iterations {
            iteration += 1
            let before = points.count
            for table in tables {
                // index_lookup(..., iterations=1): evaluate all, then remove.
                var keep = [Int]()
                keep.reserveCapacity(points.count)
                var removed = [Int]()
                for p in points {
                    var index = 16
                    if padded[p - pw - 1] == 1 { index |= 1 }
                    if padded[p - pw] == 1 { index |= 2 }
                    if padded[p - pw + 1] == 1 { index |= 4 }
                    if padded[p - 1] == 1 { index |= 8 }
                    if padded[p + 1] == 1 { index |= 32 }
                    if padded[p + pw - 1] == 1 { index |= 64 }
                    if padded[p + pw] == 1 { index |= 128 }
                    if padded[p + pw + 1] == 1 { index |= 256 }
                    if table[index] { keep.append(p) } else { removed.append(p) }
                }
                for p in removed { padded[p] = 0 }
                points = keep
            }
            if points.count == before { break }
        }
        var out = [Bool](repeating: false, count: width * height)
        for p in points { out[(p / pw - 1) * width + (p % pw - 1)] = true }
        return out
    }

    // MARK: strel_disk / is_local_maximum

    /// `strel_disk(radius)` as a list of (dy, dx) offsets with dx² + dy² ≤ radius², centre excluded.
    static func diskOffsets(radius: Double) -> [(dy: Int, dx: Int)] {
        let r = Int(radius)
        let r2 = radius * radius
        var offsets = [(dy: Int, dx: Int)]()
        for dy in -r...r {
            for dx in -r...r where !(dx == 0 && dy == 0) && Double(dx * dx + dy * dy) <= r2 {
                offsets.append((dy, dx))
            }
        }
        return offsets
    }

    /// `centrosome.cpmorphology.is_local_maximum(image, labels, footprint)`: a labelled pixel is a maximum when
    /// no pixel of the same label within the footprint is strictly brighter (plateaus are all maxima).
    static func isLocalMaximum(_ image: [Double], labels: [Int32], width: Int, height: Int,
                               footprint: [(dy: Int, dx: Int)]) -> [Bool] {
        var result = [Bool](repeating: false, count: width * height)
        image.withUnsafeBufferPointer { img in
            labels.withUnsafeBufferPointer { lab in
                for y in 0..<height {
                    for x in 0..<width {
                        let i = y * width + x
                        let l = lab[i]
                        guard l > 0 else { continue }
                        let v = img[i]
                        var isMax = true
                        for o in footprint {
                            let ny = y + o.dy, nx = x + o.dx
                            guard ny >= 0, ny < height, nx >= 0, nx < width else { continue }
                            let j = ny * width + nx
                            if lab[j] == l && v < img[j] {
                                isMax = false
                                break
                            }
                        }
                        result[i] = isMax
                    }
                }
            }
        }
        return result
    }
}
