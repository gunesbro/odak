// Cell segmentation: a port of CellProfiler 4.2.8 `IdentifySecondaryObjects` (BSD-3,
// cellprofiler/modules/identifysecondaryobjects.py `run` and `filter_labels`), method Propagation with
// regularisation λ (default 0.05), threshold Global / Otsu / two classes with the default threshold smoothing
// scale 1.3488, fill holes on, discard edge cells off. The cytoplasm image is the spec's
// (R/max R + G/max G) / 2 smoothed with CellProfiler `Smooth` "Gaussian Filter" (σ = 1 px, via
// `smooth_with_function_and_mask`). Jones T.R., Carpenter A.E., Golland P. (2005), CVBIA, LNCS 3765.
// Click-grown and drawn cells are Odak's own (not CellProfiler).

public extension Segmentation {
    /// (R / max R + G / max G) / 2, Gaussian σ = 1 px (edge-normalised, as CellProfiler's Smooth module).
    /// A channel whose maximum is ≤ 0 contributes 0.
    static func cytoplasmImage(red: Image2D<Float>, green: Image2D<Float>) -> Image2D<Float> {
        precondition(red.width == green.width && red.height == green.height, "channels must have the same size")
        let width = red.width, height = red.height
        guard width > 0, height > 0 else { return Image2D(width: width, height: height, pixels: []) }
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

    /// Cells grown from `segmentNuclei`'s result exactly as CellProfiler does: propagation is seeded with the
    /// unedited watershed labels, keeping border-touching ones (discarded nuclei still claim their territory),
    /// and each cell takes its nucleus's id. Cells of discarded nuclei are dropped. Empty when cancelled.
    static func cells(nuclei: NucleiSegmentation, cytoplasm: Image2D<Float>, _ p: SegmentationParameters,
                      isCancelled: () -> Bool = { false }) -> [CellMask] {
        let width = nuclei.width, height = nuclei.height
        precondition(cytoplasm.width == width && cytoplasm.height == height, "cytoplasm image must match the nuclei")
        guard !nuclei.nuclei.isEmpty else { return [] }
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
        let labels = secondary(cytoplasm: cytoplasm, seeds: seeds, segmented: nuclei.labels, lambda: p.propagationLambda,
                               isCancelled: isCancelled)
        guard let labels else { return [] }
        SegProfile.mark("ce.secondary")
        let result = masks(from: labels, count: nuclei.nuclei.map(\.id).max() ?? 0, width: width, height: height)
        SegProfile.mark("ce.masks")
        return result
    }

    /// Cells grown from (possibly user-edited) nucleus masks: each mask seeds propagation with its own id and the
    /// cell keeps that id. Without discarded nuclei this equals `cells(nuclei: NucleiSegmentation, …)`.
    /// Returned in the order of `nuclei`; empty when cancelled or when there are no nuclei.
    static func cells(nuclei: [CellMask], cytoplasm: Image2D<Float>, _ p: SegmentationParameters,
                      isCancelled: () -> Bool = { false }) -> [CellMask] {
        guard !nuclei.isEmpty else { return [] }
        let width = cytoplasm.width, height = cytoplasm.height
        var seeds = [Int32](repeating: 0, count: width * height)
        for nucleus in nuclei {
            precondition(nucleus.width == width && nucleus.height == height, "nucleus masks must match the image")
            precondition(nucleus.id > 0 && nucleus.id < (1 << 22), "ids must be in 1..<2^22")
            for i in 0..<seeds.count where nucleus.bits[i] { seeds[i] = Int32(nucleus.id) }
        }
        guard let labels = secondary(cytoplasm: cytoplasm, seeds: seeds, segmented: seeds,
                                     lambda: p.propagationLambda, isCancelled: isCancelled) else { return [] }
        let byId = Dictionary(grouping: masks(from: labels, count: Int(labels.max() ?? 0), width: width, height: height),
                              by: \.id)
        return nuclei.compactMap { byId[$0.id]?.first }
    }

    /// The Otsu foreground mask of IdentifySecondaryObjects: smoothed (σ = 1) cytoplasm ≥ Otsu threshold.
    internal static func foregroundMask(_ image: SegImage) -> [Bool] {
        let threshold = SegOtsu.threshold(image.pixels) * 1.0
        let smoothed = SegFilters.smoothWithMask(image, sigma: 1.3488 / 0.6744 / 2.0)
        return smoothed.pixels.map { $0 >= threshold }
    }

    /// IdentifySecondaryObjects (Propagation): threshold, propagate, fill holes, `filter_labels` (each output
    /// object takes the largest primary label it contains). Nil when cancelled.
    internal static func secondary(cytoplasm: Image2D<Float>, seeds: [Int32], segmented: [Int32], lambda: Double,
                                   isCancelled: () -> Bool) -> [Int32]? {
        let width = cytoplasm.width, height = cytoplasm.height
        guard width > 0, height > 0, !isCancelled() else { return nil }
        let image = SegImage(cytoplasm)
        let mask = foregroundMask(image)
        SegProfile.mark("ce.foreground")
        if isCancelled() { return nil }
        let propagated = SegPropagation.propagate(image: image.pixels, labels: seeds, mask: mask, width: width,
                                                  height: height, weight: lambda, isCancelled: isCancelled)
        if isCancelled() { return nil }
        let filled = SegMorphology.fillLabeledHoles(propagated, width: width, height: height,
                                                    mask: propagated.map { $0 == 0 })
        SegProfile.mark("ce.fill")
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
    /// and by the existing cells (which keep their pixels); holes are filled. The new id is max(existing) + 1.
    /// Nil when the click is outside the image, inside an existing cell or on background.
    static func cellFromClick(x: Int, y: Int, cytoplasm: Image2D<Float>, pixelSizeMicrons: Double,
                              existing: [CellMask], _ p: SegmentationParameters,
                              isCancelled: () -> Bool = { false }) -> CellMask? {
        let width = cytoplasm.width, height = cytoplasm.height
        guard x >= 0, y >= 0, x < width, y < height else { return nil }
        var taken = [Bool](repeating: false, count: width * height)
        for cell in existing {
            precondition(cell.width == width && cell.height == height, "cell masks must match the image")
            for i in 0..<taken.count where cell.bits[i] { taken[i] = true }
        }
        let click = y * width + x
        guard !taken[click] else { return nil }
        let image = SegImage(cytoplasm)
        var mask = foregroundMask(image)
        guard mask[click], !isCancelled() else { return nil }
        let size = pixelSizeMicrons > 0 && pixelSizeMicrons.isFinite ? pixelSizeMicrons : 1
        let radius = p.maxClickRadiusMicrons / size
        let r2 = radius * radius
        for py in 0..<height {
            for px in 0..<width {
                let i = py * width + px
                let dx = Double(px - x), dy = Double(py - y)
                if taken[i] || dx * dx + dy * dy > r2 { mask[i] = false }
            }
        }
        var seeds = [Int32](repeating: 0, count: width * height)
        seeds[click] = 1
        let grown = SegPropagation.propagate(image: image.pixels, labels: seeds, mask: mask, width: width,
                                             height: height, weight: p.propagationLambda, isCancelled: isCancelled)
        if isCancelled() { return nil }
        var fillable = [Bool](repeating: false, count: width * height)
        for i in 0..<fillable.count { fillable[i] = grown[i] == 0 && !taken[i] }
        let filled = SegMorphology.fillLabeledHoles(grown, width: width, height: height, mask: fillable)
        let id = (existing.map(\.id).max() ?? 0) + 1
        return CellMask(id: id, width: width, height: height, bits: filled.map { $0 == 1 })
    }

    /// A drawn cell: pixels whose centres (x + 0.5, y + 0.5) lie inside the polygon (even–odd rule). Points are
    /// in pixel coordinates (pixel (x, y) spans [x, x + 1) × [y, y + 1)). Fewer than 3 points → an empty mask.
    static func cellFromPolygon(_ points: [(x: Double, y: Double)], width: Int, height: Int, id: Int) -> CellMask {
        CellMask(id: id, width: width, height: height,
                 bits: SegRaster.fill(loops: points.count >= 3 ? [points] : [], width: width, height: height))
    }
}

/// Polygon scan conversion shared by drawn cells, splitting and outline round-trips.
enum SegRaster {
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
