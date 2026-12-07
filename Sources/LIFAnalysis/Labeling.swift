// Connected-component labelling with the numbering of `scipy.ndimage.label` (SciPy 1.9.0, BSD-3,
// `scipy/ndimage/src/_ni_label.pyx`): components are numbered 1…n in raster order of their first pixel.
// CellProfiler uses it with an all-ones 3×3 structure (8-connectivity) and centrosome's `fill_labeled_holes`
// with the default cross (4-connectivity).

enum SegLabeling {
    /// Labels the `true` pixels of a row-major mask. Returns the label image and the number of components.
    static func label(_ mask: [Bool], width: Int, height: Int, eightConnected: Bool) -> (labels: [Int32], count: Int) {
        var labels = [Int32](repeating: 0, count: width * height)
        guard width > 0, height > 0 else { return (labels, 0) }
        var parent: [Int32] = [0]
        parent.reserveCapacity(1024)
        @inline(__always)
        func find(_ a: Int32) -> Int32 {
            var x = a
            while parent[Int(x)] != x {
                let up = parent[Int(parent[Int(x)])]
                parent[Int(x)] = up   // path halving
                x = up
            }
            return x
        }
        @inline(__always)
        func merge(_ current: Int32, _ other: Int32) -> Int32 {
            if current == 0 { return find(other) }
            let ra = find(current), rb = find(other)
            if ra == rb { return ra }
            let lo = min(ra, rb)
            parent[Int(max(ra, rb))] = lo
            return lo
        }
        mask.withUnsafeBufferPointer { m in
            labels.withUnsafeMutableBufferPointer { lab in
                for y in 0..<height {
                    let row = y * width
                    for x in 0..<width {
                        let i = row + x
                        guard m[i] else { continue }
                        var current: Int32 = 0
                        if y > 0 {
                            let up = i - width
                            if eightConnected && x > 0 && lab[up - 1] != 0 { current = merge(current, lab[up - 1]) }
                            if lab[up] != 0 { current = merge(current, lab[up]) }
                            if eightConnected && x + 1 < width && lab[up + 1] != 0 { current = merge(current, lab[up + 1]) }
                        }
                        if x > 0 && lab[i - 1] != 0 { current = merge(current, lab[i - 1]) }
                        if current == 0 {
                            current = Int32(parent.count)
                            parent.append(current)
                        }
                        lab[i] = current
                    }
                }
            }
        }
        // Renumber in raster order of first appearance.
        var newLabel = [Int32](repeating: 0, count: parent.count)
        var next: Int32 = 0
        labels.withUnsafeMutableBufferPointer { lab in
            for i in 0..<lab.count where lab[i] != 0 {
                let root = Int(find(lab[i]))
                if newLabel[root] == 0 {
                    next += 1
                    newLabel[root] = next
                }
                lab[i] = newLabel[root]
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
