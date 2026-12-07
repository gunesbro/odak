// Marker-controlled watershed: a port of `skimage.segmentation.watershed` (scikit-image 0.18.3, BSD-3,
// `skimage/segmentation/_watershed.py`, `_watershed_cy.pyx` `watershed_raveled`, `heap_watershed.pxi`,
// `heap_general.pxi`; the heap code itself originates from CellProfiler) as CellProfiler 4.2.8
// `IdentifyPrimaryObjects.separate_neighboring_objects` calls it: connectivity = 3×3 ones, no compactness,
// no watershed line. Pixels are labelled when pushed; the heap orders by (value, age) and is the same
// array-backed binary heap, so ties resolve exactly as in scikit-image.

enum SegWatershed {
    private struct Item {
        var value: Double
        var age: Int
        var index: Int
        var source: Int
    }

    @inline(__always)
    private static func smaller(_ a: Item, _ b: Item) -> Bool {
        if a.value != b.value { return a.value < b.value }
        return a.age < b.age
    }

    /// `watershed(image, markers, connectivity=ones((3,3)), mask=mask)`; markers ≠ 0 are seeds (any sign).
    static func watershed(image: [Double], markers: [Int32], mask: [Bool], width: Int, height: Int,
                          isCancelled: () -> Bool) -> [Int32] {
        let pw = width + 2, ph = height + 2
        var img = [Double](repeating: 0, count: pw * ph)
        var msk = [Bool](repeating: false, count: pw * ph)
        var output = [Int32](repeating: 0, count: pw * ph)
        for y in 0..<height {
            for x in 0..<width {
                let s = y * width + x, d = (y + 1) * pw + x + 1
                img[d] = image[s]
                msk[d] = mask[s]
                output[d] = mask[s] ? markers[s] : 0
            }
        }
        // `_offsets_to_raveled_neighbors`: offsets sorted (stably) by distance, centre removed.
        let structure = [-pw, -1, 1, pw, -pw - 1, -pw + 1, pw - 1, pw + 1]

        var heap = [Item]()
        heap.reserveCapacity(1024)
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

        for index in 0..<output.count where output[index] != 0 {
            push(Item(value: img[index], age: 0, index: index, source: index))
        }
        var age = 1
        var popped = 0
        while !heap.isEmpty {
            let elem = pop()
            popped += 1
            if popped & 0xFFFF == 0 && isCancelled() { break }
            for offset in structure {
                let neighbor = elem.index + offset
                if !msk[neighbor] || output[neighbor] != 0 { continue }
                age += 1
                output[neighbor] = output[elem.index]
                push(Item(value: img[neighbor], age: age, index: neighbor, source: elem.source))
            }
        }
        var result = [Int32](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width { result[y * width + x] = output[(y + 1) * pw + x + 1] }
        }
        return result
    }
}
