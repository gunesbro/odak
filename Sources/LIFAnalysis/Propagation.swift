// The "Propagation" algorithm of Jones T.R., Carpenter A.E., Golland P. (2005) "Voronoi-based segmentation of
// cells on image manifolds", CVBIA, LNCS 3765:535–543 — a port of centrosome 1.2.3 (BSD-3)
// `centrosome/propagate.py` `propagate()` and `_propagate.pyx` (`propagate`, `distance`, `clamped_fetch`,
// `convert_to_ints`) with its heap (`heap.pxd`), as CellProfiler 4.2.8 `IdentifySecondaryObjects` (method
// Propagation) calls it.
//
// Exactly as implemented there: the step cost between 8-neighbours p, q is
//   sqrt(D² + M·λ²),  D = Σ over the 3×3 window of |I(p+o) − I(q+o)| (edge-clamped), M = Manhattan |p − q|,
// accumulated from the seeds through a priority queue whose entries are (distance as two 31-bit ints, label,
// row, column) compared lexicographically. The initial queue is the seed array in raster order, not heapified —
// reproduced here because it decides exact ties between seeds.

enum SegPropagation {
    private struct Item {
        var key: UInt64   // convert_to_ints(d): (most significant, least significant >> 1) == bitPattern >> 1 for d ≥ 0
        var tie: UInt64   // label, row, column
    }

    @inline(__always)
    private static func smaller(_ a: Item, _ b: Item) -> Bool {
        if a.key != b.key { return a.key < b.key }
        return a.tie < b.tie
    }

    @inline(__always)
    private static func tie(label: Int32, row: Int, column: Int) -> UInt64 {
        (UInt64(UInt32(bitPattern: label)) << 42) | (UInt64(row) << 21) | UInt64(column)
    }

    /// `centrosome.propagate.propagate(image, labels, mask, weight)`: returns the propagated labels. Pixels
    /// outside `mask` are never reached; seed pixels keep their label even outside the mask.
    static func propagate(image: [Double], labels: [Int32], mask: [Bool], width: Int, height: Int,
                          weight: Double, isCancelled: () -> Bool) -> [Int32] {
        precondition(width < (1 << 21) && height < (1 << 21), "image too large for the propagation queue")
        var out = [Int32](repeating: 0, count: width * height)
        var distances = [Double](repeating: -1, count: width * height)
        var heap = [Item]()
        heap.reserveCapacity(max(1000, width * height / 4))
        for i in 0..<labels.count where labels[i] > 0 { distances[i] = 0 }
        for i in 0..<labels.count where labels[i] != 0 && mask[i] {
            precondition(labels[i] > 0 && labels[i] < (1 << 22), "labels must be in 1..<2^22")
            heap.append(Item(key: 0, tie: tie(label: labels[i], row: i / width, column: i % width)))
        }

        func push(_ item: Item) {
            var child = heap.count
            heap.append(item)
            while child > 0 {
                let parent = (child + 1) / 2 - 1
                if smaller(heap[child], heap[parent]) {
                    heap.swapAt(parent, child)
                    child = parent
                } else {
                    break
                }
            }
        }
        func pop() -> Item {
            let top = heap[0]
            let last = heap.count - 1
            if last == 0 {
                heap.removeLast()
                return top
            }
            heap.swapAt(0, last)
            heap.removeLast()
            var i = 0
            var smallest = 0
            let count = heap.count
            while true {
                let l = 2 * i + 1, r = 2 * i + 2
                if l < count {
                    if smaller(heap[l], heap[i]) { smallest = l }
                    if r < count && smaller(heap[r], heap[smallest]) { smallest = r }
                } else {
                    break
                }
                if smallest == i { break }
                heap.swapAt(i, smallest)
                i = smallest
            }
            return top
        }

        let deltaI = [-1, -1, -1, 0, 0, 1, 1, 1]
        let deltaJ = [-1, 0, 1, -1, 1, -1, 0, 1]
        let w2 = weight
        var popped = 0
        image.withUnsafeBufferPointer { img in
            @inline(__always)
            func fetch(_ i: Int, _ j: Int) -> Double {
                let ci = i < 0 ? 0 : (i >= height ? height - 1 : i)
                let cj = j < 0 ? 0 : (j >= width ? width - 1 : j)
                return img[ci * width + cj]
            }
            while !heap.isEmpty {
                let elem = pop()
                popped += 1
                if popped & 0xFFFF == 0 && isCancelled() { break }
                let i1 = Int((elem.tie >> 21) & 0x1F_FFFF)
                let j1 = Int(elem.tie & 0x1F_FFFF)
                let p1 = i1 * width + j1
                guard out[p1] == 0 else { continue }
                let label = Int32(truncatingIfNeeded: elem.tie >> 42)
                out[p1] = label
                let d0 = distances[p1]
                for idx in 0..<8 {
                    let i2 = i1 + deltaI[idx], j2 = j1 + deltaJ[idx]
                    if i2 < 0 || i2 >= height || j2 < 0 || j2 >= width { continue }
                    let p2 = i2 * width + j2
                    if out[p2] > 0 || !mask[p2] { continue }
                    // distance(): 3×3 window absolute differences, then sqrt(D² + M·λ·λ)
                    var pixelDiff = 0.0
                    for di in -1...1 {
                        for dj in -1...1 {
                            let v1 = fetch(i1 + di, j1 + dj)
                            let v2 = fetch(i2 + di, j2 + dj)
                            pixelDiff += v1 > v2 ? v1 - v2 : v2 - v1
                        }
                    }
                    let manhattan = Double(abs(i1 - i2) + abs(j1 - j2))
                    let d = (pixelDiff * pixelDiff + manhattan * w2 * w2).squareRoot() + d0
                    if distances[p2] == -1 || distances[p2] > d {
                        distances[p2] = d
                        push(Item(key: d.bitPattern >> 1, tie: tie(label: label, row: i2, column: j2)))
                    }
                }
            }
        }
        for i in 0..<labels.count where labels[i] > 0 { out[i] = labels[i] }
        return out
    }
}
