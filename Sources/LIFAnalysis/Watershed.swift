// Marker-controlled watershed: a port of `skimage.segmentation.watershed` (scikit-image 0.18.3, BSD-3,
// `skimage/segmentation/_watershed.py`, `_watershed_cy.pyx` `watershed_raveled`, `heap_watershed.pxi`,
// `heap_general.pxi`; the heap code itself originates from CellProfiler) as CellProfiler 4.2.8
// `IdentifyPrimaryObjects.separate_neighboring_objects` calls it: connectivity = 3×3 ones, no compactness,
// no watershed line. Pixels are labelled when pushed; the heap orders by (value, age) and is the same
// array-backed binary heap, so ties resolve exactly as in scikit-image.

enum SegWatershed {
    struct Item: SegHeapOrdered {
        var value: Double
        var age: Int
        var index: Int
        var source: Int

        /// `heap_watershed.pxi` `smaller`: by value, then by age (insertion order).
        @inline(__always)
        static func precedes(_ a: Item, _ b: Item) -> Bool {
            if a.value != b.value { return a.value < b.value }
            return a.age < b.age
        }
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
        var heap = SegBinaryHeap<Item>(reserve: max(1000, width * height / 4))
        defer { heap.release() }
        for index in 0..<output.count where output[index] != 0 {
            heap.push(Item(value: img[index], age: 0, index: index, source: index))
        }
        var age = 1
        var popped = 0
        while let elem = heap.pop() {
            popped += 1
            if popped & 0xFFFF == 0 && isCancelled() { break }
            let label = output[elem.index]
            for offset in structure {
                let neighbor = elem.index + offset
                if !msk[neighbor] || output[neighbor] != 0 { continue }
                age += 1
                output[neighbor] = label
                heap.push(Item(value: img[neighbor], age: age, index: neighbor, source: elem.source))
            }
        }
        var result = [Int32](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width { result[y * width + x] = output[(y + 1) * pw + x + 1] }
        }
        return result
    }
}
