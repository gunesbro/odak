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
        func find(_ a: Int32) -> Int32 {
            var r = a
            while parent[Int(r)] != r { r = parent[Int(r)] }
            var x = a
            while parent[Int(x)] != r {
                let next = parent[Int(x)]
                parent[Int(x)] = r
                x = next
            }
            return r
        }
        func union(_ a: Int32, _ b: Int32) -> Int32 {
            let ra = find(a), rb = find(b)
            if ra == rb { return ra }
            let lo = min(ra, rb)
            parent[Int(ra)] = lo
            parent[Int(rb)] = lo
            return lo
        }
        for y in 0..<height {
            for x in 0..<width {
                let i = y * width + x
                guard mask[i] else { continue }
                var current: Int32 = 0
                func consider(_ nx: Int, _ ny: Int) {
                    guard nx >= 0, nx < width, ny >= 0 else { return }
                    let l = labels[ny * width + nx]
                    guard l != 0 else { return }
                    current = current == 0 ? find(l) : union(current, l)
                }
                if eightConnected { consider(x - 1, y - 1) }
                consider(x, y - 1)
                if eightConnected { consider(x + 1, y - 1) }
                consider(x - 1, y)
                if current == 0 {
                    current = Int32(parent.count)
                    parent.append(current)
                }
                labels[i] = current
            }
        }
        // Renumber in raster order of first appearance.
        var newLabel = [Int32](repeating: 0, count: parent.count)
        var next: Int32 = 0
        for i in 0..<labels.count where labels[i] != 0 {
            let root = find(labels[i])
            if newLabel[Int(root)] == 0 {
                next += 1
                newLabel[Int(root)] = next
            }
            labels[i] = newLabel[Int(root)]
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
