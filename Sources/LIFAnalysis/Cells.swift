// Cell segmentation: a port of CellProfiler 4.2.8 `IdentifySecondaryObjects` (BSD-3,
// cellprofiler/modules/identifysecondaryobjects.py `run` and `filter_labels`), method Propagation with
// regularisation λ (default 0.05), threshold Global / Otsu / two classes with IdentifySecondaryObjects' threshold
// smoothing scale 0 (the module sets it in `create_settings`, identifysecondaryobjects.py:425, so
// `Threshold.apply_threshold` compares the unsmoothed image), fill holes on, discard edge cells off. The
// cytoplasm image is the spec's (R/max R + G/max G) / 2 smoothed with CellProfiler `Smooth` "Gaussian Filter"
// (σ = 1 px, via `smooth_with_function_and_mask`). Jones T.R., Carpenter A.E., Golland P. (2005), CVBIA,
// LNCS 3765. Click-grown and drawn cells are Odak's own (not CellProfiler).

import LIFKit

public extension Array where Element == CellMask {
    /// An image-sized label map (0 = no cell, otherwise the cell id; on overlap the later cell wins), built once
    /// in O(pixels + Σ bounding-box areas) for algorithms that need per-pixel lookups. Cells that cannot be
    /// represented are skipped, never mislabelled: ids ≤ 0 or > Int32.max, a repeated id (the first cell with
    /// that id is kept), and masks of another image size.
    func labelMap(width: Int, height: Int) -> [Int32] {
        var map = [Int32](repeating: 0, count: width * height)
        var seen = Set<Int>()
        for cell in self where cell.width == width && cell.height == height && cell.id > 0 && cell.id <= Int(Int32.max) {
            guard seen.insert(cell.id).inserted else { continue }
            let label = Int32(cell.id)
            cell.forEachPixel { x, y in map[y * width + x] = label }
        }
        return map
    }
}

extension CellMask {
    /// Calls `body(x, y)` for every set pixel, in raster order, visiting only the bounding box.
    @inline(__always)
    func forEachPixel(_ body: (Int, Int) -> Void) {
        let box = bounds, w = box.width
        for y in box.minY..<box.maxY {
            let row = (y - box.minY) * w
            for x in box.minX..<box.maxX where localBits[row + x - box.minX] { body(x, y) }
        }
    }
}

public extension Segmentation {
    /// (R / max R + G / max G) / 2, Gaussian σ = 1 px (edge-normalised, as CellProfiler's Smooth module).
    /// A channel whose maximum is ≤ 0 contributes 0.
    ///
    /// With `.cellProfiler` scales (the app) every step reproduces the pinned pipeline's dtypes: the planes loaded
    /// as float32 `raw / scale`; RescaleIntensity "Divide by the image's maximum" (float32 ÷ the float32 maximum);
    /// ImageMath Average (float32 sum, halved in float32); Smooth "Gaussian Filter" (`gaussian_filter` writes each
    /// axis pass as float32, divided by the float64 bleed + eps, stored as float32 by the Image constructor). The
    /// result equals CellProfiler's cytoplasm image exactly (validation gate). If either scale is `.rawDouble`,
    /// the ratio and the smoothing are computed in Double on the raw values and rounded once.
    static func cytoplasmImage(red: Image2D<Float>, redScale: IntensityScale, green: Image2D<Float>,
                               greenScale: IntensityScale) -> Image2D<Float> {
        HeavyWorkProbe.note("cytoplasm image")
        precondition(red.width == green.width && red.height == green.height, "channels must have the same size")
        let width = red.width, height = red.height
        guard width > 0, height > 0 else { return Image2D(width: width, height: height, pixels: []) }
        guard let redMaximum = redScale.rawMaximum, let greenMaximum = greenScale.rawMaximum else {
            let maxR = Double(red.pixels.max() ?? 0), maxG = Double(green.pixels.max() ?? 0)
            var sum = SegImage(width: width, height: height)
            for i in 0..<sum.pixels.count {
                let r = maxR > 0 ? Double(red.pixels[i]) / maxR : 0
                let g = maxG > 0 ? Double(green.pixels[i]) / maxG : 0
                sum.pixels[i] = (r + g) / 2
            }
            let smoothed = SegFilters.smoothWithMask(sum, sigma: 1)
            return Image2D(width: width, height: height, pixels: smoothed.pixels.map { Float($0) })
        }
        let rs = Float(redMaximum), gs = Float(greenMaximum)
        let r32 = red.pixels.map { $0 / rs }, g32 = green.pixels.map { $0 / gs }
        let maxR = r32.max() ?? 0, maxG = g32.max() ?? 0
        var average = SegImage(width: width, height: height)
        for i in 0..<average.pixels.count {
            let r: Float = maxR > 0 ? r32[i] / maxR : 0
            let g: Float = maxG > 0 ? g32[i] / maxG : 0
            average.pixels[i] = Double((r + g) / 2)
        }
        let smoothed = SegFilters.smoothWithMask(average, sigma: 1, float32: true)
        return Image2D(width: width, height: height, pixels: smoothed.pixels.map { Float($0) })
    }

    /// IdentifySecondaryObjects' global Otsu threshold of a cytoplasm image (a float32 image in CellProfiler, so
    /// the histogram has float32 edges and centres). Cytoplasm pixels ≥ this value are foreground.
    static func cytoplasmThreshold(_ cytoplasm: Image2D<Float>) -> Double {
        SegOtsu.threshold(cytoplasm.pixels.map { Double($0) }, float32: true) * 1.0
    }

    /// Cells grown from `nuclei(…)`'s result exactly as CellProfiler does: propagation is seeded with the
    /// unedited watershed labels, keeping border-touching ones (discarded nuclei still claim their territory),
    /// and each cell takes its nucleus's id. Cells of discarded nuclei are dropped. Use this for automatic runs.
    static func cells(nuclei: NucleiSegmentation, cytoplasm: Image2D<Float>, _ p: SegmentationParameters,
                      isCancelled: () -> Bool = { false }) -> CellSegmentation {
        guard !nuclei.wasCancelled else { return .cancelled }
        let width = nuclei.width, height = nuclei.height
        precondition(cytoplasm.width == width && cytoplasm.height == height, "cytoplasm image must match the nuclei")
        guard !nuclei.nuclei.isEmpty else { return CellSegmentation(cells: []) }
        // labels_in = unedited labels, minus objects removed by filtering unless they touch the image edge.
        var seeds = nuclei.uneditedLabels
        let maxLabel = Int(seeds.max() ?? 0)
        var touching = [Bool](repeating: false, count: maxLabel + 1)
        for x in 0..<width {
            touching[Int(seeds[x])] = true
            touching[Int(seeds[(height - 1) * width + x])] = true
        }
        for y in 0..<height {
            touching[Int(seeds[y * width])] = true
            touching[Int(seeds[y * width + width - 1])] = true
        }
        for i in 0..<seeds.count where !touching[Int(seeds[i])] && nuclei.labels[i] == 0 { seeds[i] = 0 }
        guard let labels = secondary(cytoplasm: cytoplasm, seeds: seeds, segmented: nuclei.labels,
                                     lambda: p.propagationLambda, isCancelled: isCancelled) else { return .cancelled }
        return CellSegmentation(cells: masks(from: labels, count: nuclei.nuclei.map(\.id).max() ?? 0,
                                             width: width, height: height))
    }

    /// Cells grown from (possibly user-edited) nucleus masks: each mask seeds propagation with its own id and the
    /// cell keeps that id (on overlap the later mask wins; a nucleus left without pixels gets no cell). Not the
    /// CellProfiler result when nuclei were discarded at the border — automatic runs use `cells(nuclei:…)`.
    /// Returned in the order of `nuclei`.
    static func cells(seededBy nuclei: [CellMask], cytoplasm: Image2D<Float>, _ p: SegmentationParameters,
                      isCancelled: () -> Bool = { false }) -> CellSegmentation {
        guard !isCancelled() else { return .cancelled }
        guard !nuclei.isEmpty else { return CellSegmentation(cells: []) }
        let width = cytoplasm.width, height = cytoplasm.height
        for nucleus in nuclei {
            precondition(nucleus.width == width && nucleus.height == height, "nucleus masks must match the image")
            precondition(nucleus.id > 0 && nucleus.id < (1 << 22), "ids must be in 1..<2^22")
        }
        let seeds = nuclei.labelMap(width: width, height: height)
        guard let labels = secondary(cytoplasm: cytoplasm, seeds: seeds, segmented: seeds,
                                     lambda: p.propagationLambda, isCancelled: isCancelled) else { return .cancelled }
        let byId = Dictionary(grouping: masks(from: labels, count: Int(labels.max() ?? 0), width: width, height: height),
                              by: \.id)
        return CellSegmentation(cells: nuclei.compactMap { byId[$0.id]?.first })
    }

    /// The foreground mask of IdentifySecondaryObjects: cytoplasm ≥ its Otsu threshold (smoothing scale 0).
    internal static func foregroundMask(_ image: SegImage) -> [Bool] {
        // The cytoplasm image is float32 (Image2D<Float>), as CellProfiler's is: float32 histogram.
        let threshold = SegOtsu.threshold(image.pixels, float32: true) * 1.0
        return image.pixels.map { $0 >= threshold }
    }

    /// IdentifySecondaryObjects (Propagation): threshold, propagate, fill holes, `filter_labels` (each output
    /// object takes the largest primary label it contains). Nil when cancelled.
    internal static func secondary(cytoplasm: Image2D<Float>, seeds: [Int32], segmented: [Int32], lambda: Double,
                                   isCancelled: () -> Bool) -> [Int32]? {
        HeavyWorkProbe.note("segment cells")
        let width = cytoplasm.width, height = cytoplasm.height
        guard !isCancelled() else { return nil }
        guard width > 0, height > 0 else { return [] }
        let image = SegImage(cytoplasm)
        let mask = foregroundMask(image)
        if isCancelled() { return nil }
        let propagated = SegPropagation.propagate(image: image.pixels, labels: seeds, mask: mask, width: width,
                                                  height: height, weight: lambda, isCancelled: isCancelled)
        if isCancelled() { return nil }
        let filled = SegMorphology.fillLabeledHoles(propagated, width: width, height: height,
                                                    mask: propagated.map { $0 == 0 })
        // filter_labels: lookup = scipy.ndimage.maximum(segmented, labels_out, range(max_out + 1)); lookup[0] = 0
        let maxOut = Int(filled.max() ?? 0)
        guard maxOut > 0 else { return filled }
        var lookup = [Int32](repeating: 0, count: maxOut + 1)
        for i in 0..<filled.count where filled[i] > 0 {
            let l = Int(filled[i])
            if segmented[i] > lookup[l] { lookup[l] = segmented[i] }
        }
        lookup[0] = 0
        return filled.map { lookup[Int($0)] }
    }

    /// Odak's click-to-outline (not CellProfiler): grows one cell from the clicked pixel by the same propagation
    /// over the cytoplasm image, bounded by its Otsu foreground mask, by `maxClickRadiusMicrons` around the click
    /// and by the existing cells (which keep their pixels); enclosed holes are filled except into existing cells.
    /// The new id is max(existing) + 1. `cells` is empty when the click is outside the image, inside an
    /// existing cell or on background; `wasCancelled` when cancelled.
    static func cellFromClick(x: Int, y: Int, cytoplasm: Image2D<Float>, pixelSizeMicrons: Double,
                              existing: [CellMask], _ p: SegmentationParameters,
                              isCancelled: () -> Bool = { false }) -> CellSegmentation {
        HeavyWorkProbe.note("cell from click")
        guard !isCancelled() else { return .cancelled }
        let width = cytoplasm.width, height = cytoplasm.height
        guard x >= 0, y >= 0, x < width, y < height else { return CellSegmentation(cells: []) }
        for cell in existing {
            precondition(cell.width == width && cell.height == height, "cell masks must match the image")
        }
        let taken = existing.labelMap(width: width, height: height)
        let click = y * width + x
        guard taken[click] == 0 else { return CellSegmentation(cells: []) }
        let image = SegImage(cytoplasm)
        var mask = foregroundMask(image)
        guard mask[click] else { return CellSegmentation(cells: []) }
        if isCancelled() { return .cancelled }
        let size = pixelSizeMicrons > 0 && pixelSizeMicrons.isFinite ? pixelSizeMicrons : 1
        let radius = p.maxClickRadiusMicrons / size
        let r2 = radius * radius
        for py in 0..<height {
            for px in 0..<width {
                let i = py * width + px
                let dx = Double(px - x), dy = Double(py - y)
                if taken[i] != 0 || dx * dx + dy * dy > r2 { mask[i] = false }
            }
        }
        var seeds = [Int32](repeating: 0, count: width * height)
        seeds[click] = 1
        let grown = SegPropagation.propagate(image: image.pixels, labels: seeds, mask: mask, width: width,
                                             height: height, weight: p.propagationLambda, isCancelled: isCancelled)
        if isCancelled() { return .cancelled }
        var fillable = [Bool](repeating: false, count: width * height)
        for i in 0..<fillable.count { fillable[i] = grown[i] == 0 && taken[i] == 0 }
        let filled = SegMorphology.fillLabeledHoles(grown, width: width, height: height, mask: fillable)
        let id = CellEdit.nextId(existing)
        let cell = masks(from: filled, count: 1, width: width, height: height).first
        return CellSegmentation(cells: cell.map {
            [CellMask(id: id, width: width, height: height, bounds: $0.bounds, localBits: $0.localBits)]
        } ?? [])
    }

    /// A drawn cell: pixels whose centres (x + 0.5, y + 0.5) lie inside the polygon (even–odd rule). Points are
    /// in pixel coordinates (pixel (x, y) spans [x, x + 1) × [y, y + 1)). Fewer than 3 points → an empty mask.
    static func cellFromPolygon(_ points: [(x: Double, y: Double)], width: Int, height: Int, id: Int) -> CellMask {
        let (box, bits) = SegRaster.fillLocal(loops: points.count >= 3 ? [points] : [], width: width, height: height)
        return CellMask(id: id, width: width, height: height, bounds: box, localBits: bits)
    }
}

/// Polygon scan conversion shared by drawn cells, splitting and outline round-trips.
enum SegRaster {
    /// Even–odd fill restricted to the loops' bounding box (clamped to the image): the box and its local bits.
    static func fillLocal(loops: [[(x: Double, y: Double)]], width: Int, height: Int) -> (PixelRect, [Bool]) {
        let valid = loops.filter { $0.count >= 3 && $0.allSatisfy { $0.x.isFinite && $0.y.isFinite } }
        let xs = valid.flatMap { $0.map(\.x) }, ys = valid.flatMap { $0.map(\.y) }
        guard let x0 = xs.min(), let x1 = xs.max(), let y0 = ys.min(), let y1 = ys.max(), width > 0, height > 0 else {
            return (PixelRect(minX: 0, minY: 0, maxX: 0, maxY: 0), [])
        }
        let minX = max(0, min(width, Int(max(-1, x0).rounded(.down)))), maxX = max(minX, min(width, Int(min(Double(width) + 1, x1).rounded(.up))))
        let minY = max(0, min(height, Int(max(-1, y0).rounded(.down)))), maxY = max(minY, min(height, Int(min(Double(height) + 1, y1).rounded(.up))))
        let box = PixelRect(minX: minX, minY: minY, maxX: maxX, maxY: maxY)
        guard !box.isEmpty else { return (box, []) }
        // Shift into the box and fill there (pixel centres keep their relative positions).
        let shifted = valid.map { loop in loop.map { (x: $0.x - Double(minX), y: $0.y - Double(minY)) } }
        return (box, fill(loops: shifted, width: box.width, height: box.height))
    }

    /// Even–odd fill of one or more closed loops, sampled at pixel centres.
    static func fill(loops: [[(x: Double, y: Double)]], width: Int, height: Int) -> [Bool] {
        var bits = [Bool](repeating: false, count: max(0, width * height))
        guard width > 0, height > 0 else { return bits }
        var crossings = [Double]()
        for row in 0..<height {
            let yc = Double(row) + 0.5
            crossings.removeAll(keepingCapacity: true)
            for loop in loops where loop.count >= 3 && loop.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) {
                for k in 0..<loop.count {
                    let a = loop[k], b = loop[(k + 1) % loop.count]
                    guard (a.y > yc) != (b.y > yc) else { continue }
                    let x = a.x + (yc - a.y) * (b.x - a.x) / (b.y - a.y)
                    crossings.append(min(max(x, -1), Double(width) + 1))
                }
            }
            guard crossings.count >= 2 else { continue }
            crossings.sort()
            var k = 0
            while k + 1 < crossings.count {
                // centres xc with crossings[k] <= xc < crossings[k + 1]
                let first = max(0, Int((crossings[k] - 0.5).rounded(.up)))
                let last = min(width - 1, Int((crossings[k + 1] - 0.5).rounded(.up)) - 1)
                if first <= last {
                    for col in first...last { bits[row * width + col] = true }
                }
                k += 2
            }
        }
        return bits
    }
}
