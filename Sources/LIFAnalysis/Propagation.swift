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
    struct Item: SegHeapOrdered {
        var key: UInt64   // convert_to_ints(d): (most significant, least significant >> 1) == bitPattern >> 1 for d ≥ 0
        var tie: UInt64   // label, row, column

        /// centrosome `heap.pxd` `smaller`: lexicographic over (distance high, distance low, label, row, column).
        @inline(__always)
        static func precedes(_ a: Item, _ b: Item) -> Bool {
            if a.key != b.key { return a.key < b.key }
            return a.tie < b.tie
        }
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
        let n = width * height
        var out = [Int32](repeating: 0, count: n)
        guard n > 0 else { return out }
        var distances = [Double](repeating: -1, count: n)
        var seeds = [Item]()
        for i in 0..<n where labels[i] > 0 { distances[i] = 0 }
        for i in 0..<n where labels[i] != 0 && mask[i] {
            precondition(labels[i] > 0 && labels[i] < (1 << 22), "labels must be in 1..<2^22")
            seeds.append(Item(key: 0, tie: tie(label: labels[i], row: i / width, column: i % width)))
        }
        // The heap starts as the seed array in raster order (heap_from_numpy2 does not heapify).
        let heap = SegBinaryHeap<Item>(initial: seeds, reserve: max(1000, n / 2))
        let w2 = weight
        let deltaI = [-1, -1, -1, 0, 0, 1, 1, 1]
        let deltaJ = [-1, 0, 1, -1, 1, -1, 0, 1]
        let window = [-width - 1, -width, -width + 1, -1, 0, 1, width - 1, width, width + 1]
        var popped = 0
        image.withUnsafeBufferPointer { imgBuffer in
        mask.withUnsafeBufferPointer { maskBuffer in
        out.withUnsafeMutableBufferPointer { outBuffer in
        distances.withUnsafeMutableBufferPointer { distBuffer in
            let img = imgBuffer.baseAddress!, msk = maskBuffer.baseAddress!
            let lab = outBuffer.baseAddress!, dist = distBuffer.baseAddress!
            @inline(__always)
            func fetch(_ i: Int, _ j: Int) -> Double {
                let ci = i < 0 ? 0 : (i >= height ? height - 1 : i)
                let cj = j < 0 ? 0 : (j >= width ? width - 1 : j)
                return img[ci * width + cj]
            }
            while let elem = heap.pop() {
                popped += 1
                if popped & 0xFFFF == 0 && isCancelled() { break }
                let i1 = Int((elem.tie >> 21) & 0x1F_FFFF)
                let j1 = Int(elem.tie & 0x1F_FFFF)
                let p1 = i1 * width + j1
                guard lab[p1] == 0 else { continue }
                let label = Int32(truncatingIfNeeded: elem.tie >> 42)
                lab[p1] = label
                let d0 = dist[p1]
                let interior = i1 >= 2 && i1 < height - 2 && j1 >= 2 && j1 < width - 2
                for idx in 0..<8 {
                    let i2 = i1 + deltaI[idx], j2 = j1 + deltaJ[idx]
                    if i2 < 0 || i2 >= height || j2 < 0 || j2 >= width { continue }
                    let p2 = i2 * width + j2
                    if lab[p2] > 0 || !msk[p2] { continue }
                    // distance(): 3×3 window absolute differences (edge-clamped), then sqrt(D² + M·λ·λ)
                    var pixelDiff = 0.0
                    if interior {
                        for o in window {
                            let v1 = img[p1 + o], v2 = img[p2 + o]
                            pixelDiff += v1 > v2 ? v1 - v2 : v2 - v1
                        }
                    } else {
                        for di in -1...1 {
                            for dj in -1...1 {
                                let v1 = fetch(i1 + di, j1 + dj)
                                let v2 = fetch(i2 + di, j2 + dj)
                                pixelDiff += v1 > v2 ? v1 - v2 : v2 - v1
                            }
                        }
                    }
                    let manhattan = Double(abs(i1 - i2) + abs(j1 - j2))
                    let d = (pixelDiff * pixelDiff + manhattan * w2 * w2).squareRoot() + d0
                    if dist[p2] == -1 || dist[p2] > d {
                        dist[p2] = d
                        heap.push(Item(key: d.bitPattern >> 1, tie: tie(label: label, row: i2, column: j2)))
                    }
                }
            }
        }
        }
        }
        }
        for i in 0..<n where labels[i] > 0 { out[i] = labels[i] }
        return out
    }
}

/// Strict ordering for `SegBinaryHeap` elements.
protocol SegHeapOrdered {
    static func precedes(_ a: Self, _ b: Self) -> Bool
}

/// The array-backed binary min-heap of centrosome's `heap.pxd` / scikit-image's `heap_general.pxi`
/// (`heappush`, `heappop`): the same sift-up and sift-down decisions, so equal-priority items come out in the
/// same order. Built from an initial array as-is (no heapify), as `heap_from_numpy2` does.
final class SegBinaryHeap<Element: SegHeapOrdered> {
    private var storage: UnsafeMutablePointer<Element>
    private var capacity: Int
    private(set) var count: Int

    init(initial: [Element] = [], reserve: Int = 1000) {
        capacity = max(reserve, initial.count, 1)
        storage = UnsafeMutablePointer<Element>.allocate(capacity: capacity)
        count = initial.count
        initial.withUnsafeBufferPointer { b in
            if let base = b.baseAddress { storage.initialize(from: base, count: b.count) }
        }
    }

    deinit {
        storage.deinitialize(count: count)
        storage.deallocate()
    }

    @inline(__always)
    func push(_ item: Element) {
        if count == capacity {
            let grown = UnsafeMutablePointer<Element>.allocate(capacity: capacity * 2)
            grown.moveInitialize(from: storage, count: count)
            storage.deallocate()
            storage = grown
            capacity *= 2
        }
        var child = count
        count += 1
        while child > 0 {
            let parent = (child + 1) / 2 - 1
            if Element.precedes(item, storage[parent]) {
                (storage + child).initialize(to: (storage + parent).move())
                child = parent
            } else {
                break
            }
        }
        (storage + child).initialize(to: item)
    }

    @inline(__always)
    func pop() -> Element? {
        guard count > 0 else { return nil }
        let top = storage.move()
        count -= 1
        if count == 0 { return top }
        // The last element goes to the root and sifts down.
        let item = (storage + count).move()
        var i = 0
        while true {
            let l = 2 * i + 1, r = 2 * i + 2
            guard l < count else { break }
            var smallest = i
            if Element.precedes(storage[l], item) { smallest = l }
            if r < count && Element.precedes(storage[r], smallest == i ? item : storage[l]) { smallest = r }
            if smallest == i { break }
            (storage + i).initialize(to: (storage + smallest).move())
            i = smallest
        }
        (storage + i).initialize(to: item)
        return top
    }
}
