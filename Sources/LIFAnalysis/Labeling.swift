// Connected-component labelling with the numbering of `scipy.ndimage.label` (SciPy 1.9.0, BSD-3,
// `scipy/ndimage/src/_ni_label.pyx`): components are numbered 1…n in raster order of their first pixel.
// CellProfiler uses it with an all-ones 3×3 structure (8-connectivity) and centrosome's `fill_labeled_holes`
// with the default cross (4-connectivity).

enum SegLabeling {
    /// Labels the `true` pixels of a row-major mask. Returns the label image and the number of components.
    /// Run-based union-find: runs of a row join the overlapping runs of the row above (touching diagonally too
    /// when 8-connected); components are then numbered by their first run in raster order.
    static func label(_ mask: [Bool], width: Int, height: Int, eightConnected: Bool) -> (labels: [Int32], count: Int) {
        var labels = [Int32](repeating: 0, count: width * height)
        guard width > 0, height > 0 else { return (labels, 0) }
        var runStart = [Int32](), runEnd = [Int32](), runRow = [Int32](), parent = [Int32]()
        runStart.reserveCapacity(1024)
        runEnd.reserveCapacity(1024)
        runRow.reserveCapacity(1024)
        parent.reserveCapacity(1024)
        @inline(__always)
        func find(_ a: Int) -> Int {
            var x = a
            while Int(parent[x]) != x {
                let up = Int(parent[Int(parent[x])])
                parent[x] = Int32(up)   // path halving
                x = up
            }
            return x
        }
        let reach = eightConnected ? 1 : 0
        var previousFirst = 0, previousCount = 0
        mask.withUnsafeBufferPointer { m in
            for y in 0..<height {
                let row = y * width
                let first = runStart.count
                var x = 0
                while x < width {
                    guard m[row + x] else {
                        x += 1
                        continue
                    }
                    let start = x
                    while x < width && m[row + x] { x += 1 }
                    let run = runStart.count
                    runStart.append(Int32(start))
                    runEnd.append(Int32(x))
                    runRow.append(Int32(y))
                    parent.append(Int32(run))
                    // Join the overlapping runs of the previous row.
                    for k in previousFirst..<(previousFirst + previousCount) {
                        let ps = Int(runStart[k]), pe = Int(runEnd[k])
                        if pe + reach <= start { continue }
                        if ps >= x + reach { break }
                        let ra = find(run), rb = find(k)
                        if ra != rb { parent[max(ra, rb)] = Int32(min(ra, rb)) }
                    }
                }
                previousFirst = first
                previousCount = runStart.count - first
            }
        }
        // Number components by their first run in raster order and paint the runs.
        var number = [Int32](repeating: 0, count: parent.count)
        var next: Int32 = 0
        labels.withUnsafeMutableBufferPointer { lab in
            for run in 0..<parent.count {
                let root = find(run)
                if number[root] == 0 {
                    next += 1
                    number[root] = next
                }
                let value = number[root]
                let base = Int(runRow[run]) * width
                for x in Int(runStart[run])..<Int(runEnd[run]) { lab[base + x] = value }
            }
        }
        return (labels, Int(next))
    }

    /// centrosome `cpmorphology.relabel`: renumbers the labels present to 1…n keeping their order.
    static func relabel(_ labels: [Int32]) -> (labels: [Int32], count: Int) {
        let maxLabel = Int(labels.max() ?? 0)
        guard maxLabel > 0 else { return (labels, 0) }
        var present = [Bool](repeating: false, count: maxLabel + 1)
        for l in labels where l > 0 { present[Int(l)] = true }
        var table = [Int32](repeating: 0, count: maxLabel + 1)
        var n: Int32 = 0
        for l in 1...maxLabel where present[l] {
            n += 1
            table[l] = n
        }
        return (labels.map { $0 > 0 ? table[Int($0)] : 0 }, Int(n))
    }
}
