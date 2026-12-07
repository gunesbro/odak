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
        SegProfile.mark("pr.begin")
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
        // Phase 1 — exactly centrosome's queue: the heap starts as the seed array in raster order
        // (heap_from_numpy2 does not heapify), and how its seeds come out decides exact ties next to them.
        // Phase 2 — once only positive distances remain, every entry differs from every other in the strict
        // order (distance key, label, row, column), so any exact priority queue pops the same sequence; an
        // indexed 4-ary heap that keeps only the first-popping entry per pixel does it with fewer operations.
        // (Entries that would pop later for the same pixel are skipped by centrosome anyway.)
        var heap = SegBinaryHeap<Item>(initial: seeds, reserve: max(1000, seeds.count + 64))
        var queue = SegIndexedQuadHeap(pixels: n)
        defer {
            heap.release()
            queue.release()
        }
        var phaseTwo = false
        let w2 = weight
        let deltaI = [-1, -1, -1, 0, 0, 1, 1, 1]
        let deltaJ = [-1, 0, 1, -1, 1, -1, 0, 1]
        // 5×5 neighbourhood offsets around p1; the 3×3 window of neighbour k starts at windowStart[k].
        var around = [Int]()
        for di in -2...2 { for dj in -2...2 { around.append(di * width + dj) } }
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
            let local = UnsafeMutablePointer<Double>.allocate(capacity: 25)
            defer { local.deallocate() }
            local.initialize(repeating: 0, count: 25)
            while true {
                let next: Item
                if !phaseTwo {
                    guard let top = heap.peek() else { break }
                    if top.key != 0 {
                        // Hand the remaining (positive) entries over to the indexed queue.
                        phaseTwo = true
                        SegProfile.mark("pr.phase1(\(popped) pops)")
                        while let item = heap.pop() {
                            let p = Int((item.tie >> 21) & 0x1F_FFFF) * width + Int(item.tie & 0x1F_FFFF)
                            if lab[p] == 0 { queue.offer(item, pixel: p) }
                        }
                        continue
                    }
                    next = heap.pop()!
                } else {
                    guard let item = queue.pop() else { break }
                    next = item
                }
                popped += 1
                if popped & 0xFFFF == 0 && isCancelled() { break }
                let i1 = Int((next.tie >> 21) & 0x1F_FFFF)
                let j1 = Int(next.tie & 0x1F_FFFF)
                let p1 = i1 * width + j1
                guard lab[p1] == 0 else { continue }
                let label = Int32(truncatingIfNeeded: next.tie >> 42)
                lab[p1] = label
                let d0 = dist[p1]
                let interior = i1 >= 2 && i1 < height - 2 && j1 >= 2 && j1 < width - 2
                if interior {
                    for k in 0..<25 { local[k] = img[p1 + around[k]] }
                }
                for idx in 0..<8 {
                    let i2 = i1 + deltaI[idx], j2 = j1 + deltaJ[idx]
                    if i2 < 0 || i2 >= height || j2 < 0 || j2 >= width { continue }
                    let p2 = i2 * width + j2
                    if lab[p2] > 0 || !msk[p2] { continue }
                    // d = step + d0 ≥ d0, so a pixel already at distance ≤ d0 can never be improved: skip the work.
                    let known = dist[p2]
                    if known != -1 && known <= d0 { continue }
                    // distance(): 3×3 window absolute differences (edge-clamped), then sqrt(D² + M·λ·λ)
                    var pixelDiff = 0.0
                    if interior {
                        let s1 = 6, s2 = 6 + deltaI[idx] * 5 + deltaJ[idx]   // window origins in the 5×5 block
                        for di in 0..<3 {
                            for dj in 0..<3 {
                                let v1 = local[s1 + di * 5 + dj], v2 = local[s2 + di * 5 + dj]
                                pixelDiff += v1 > v2 ? v1 - v2 : v2 - v1
                            }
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
                    if known == -1 || known > d {
                        dist[p2] = d
                        let item = Item(key: d.bitPattern >> 1, tie: tie(label: label, row: i2, column: j2))
                        if phaseTwo { queue.offer(item, pixel: p2) } else { heap.push(item) }
                    }
                }
            }
        }
        }
        }
        }
        SegProfile.mark("pr.phase2(\(popped) pops)")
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
/// same order. Built from an initial array as-is (no heapify), as `heap_from_numpy2` does. A value type over
/// raw storage (no runtime exclusivity checks in the hot loop); call `release()` when done.
struct SegBinaryHeap<Element: SegHeapOrdered> {
    private var storage: UnsafeMutablePointer<Element>
    private var capacity: Int
    private(set) var count: Int

    init(initial: [Element] = [], reserve: Int = 1000) {
        capacity = max(reserve, initial.count, 1)
        storage = UnsafeMutablePointer<Element>.allocate(capacity: capacity)
        count = initial.count
        let target = storage
        initial.withUnsafeBufferPointer { b in
            if let base = b.baseAddress { target.initialize(from: base, count: b.count) }
        }
    }

    mutating func release() {
        storage.deinitialize(count: count)
        storage.deallocate()
        count = 0
        capacity = 0
    }

    func peek() -> Element? { count > 0 ? storage[0] : nil }

    @inline(__always)
    mutating func push(_ item: Element) {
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
    mutating func pop() -> Element? {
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

/// A 4-ary min-heap of propagation entries with at most one entry per pixel: `offer` keeps whichever of the
/// pixel's entries comes first in `SegPropagation.Item.precedes` order (decrease-key), `pop` removes the minimum.
/// Raw storage sized for one entry per pixel; call `release()` when done.
struct SegIndexedQuadHeap {
    typealias Item = SegPropagation.Item
    private let items: UnsafeMutablePointer<Item>
    private let pixelOf: UnsafeMutablePointer<Int32>
    private let position: UnsafeMutablePointer<Int32>
    private let pixels: Int
    private(set) var count = 0

    init(pixels: Int) {
        self.pixels = max(pixels, 1)
        items = .allocate(capacity: self.pixels)
        pixelOf = .allocate(capacity: self.pixels)
        position = .allocate(capacity: self.pixels)
        position.initialize(repeating: -1, count: self.pixels)
    }

    func release() {
        items.deallocate()
        pixelOf.deallocate()
        position.deallocate()
    }

    @inline(__always)
    mutating func offer(_ item: Item, pixel: Int) {
        let at = Int(position[pixel])
        if at >= 0 {
            guard Item.precedes(item, items[at]) else { return }
            siftUp(from: at, item: item, pixel: Int32(pixel))
        } else {
            count += 1
            siftUp(from: count - 1, item: item, pixel: Int32(pixel))
        }
    }

    @inline(__always)
    mutating func pop() -> Item? {
        guard count > 0 else { return nil }
        let top = items[0]
        position[Int(pixelOf[0])] = -1
        count -= 1
        if count > 0 { siftDown(item: items[count], pixel: pixelOf[count]) }
        return top
    }

    @inline(__always)
    private func place(_ item: Item, _ pixel: Int32, at index: Int) {
        items[index] = item
        pixelOf[index] = pixel
        position[Int(pixel)] = Int32(index)
    }

    @inline(__always)
    private func siftUp(from start: Int, item: Item, pixel: Int32) {
        var i = start
        while i > 0 {
            let parent = (i - 1) >> 2
            guard Item.precedes(item, items[parent]) else { break }
            place(items[parent], pixelOf[parent], at: i)
            i = parent
        }
        place(item, pixel, at: i)
    }

    @inline(__always)
    private func siftDown(item: Item, pixel: Int32) {
        var i = 0
        while true {
            let first = 4 * i + 1
            guard first < count else { break }
            var best = first
            let last = min(first + 4, count)
            var c = first + 1
            while c < last {
                if Item.precedes(items[c], items[best]) { best = c }
                c += 1
            }
            guard Item.precedes(items[best], item) else { break }
            place(items[best], pixelOf[best], at: i)
            i = best
        }
        place(item, pixel, at: i)
    }
}
