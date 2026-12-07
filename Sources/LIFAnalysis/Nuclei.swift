// Nucleus segmentation: a port of CellProfiler 4.2.8 `IdentifyPrimaryObjects` (BSD-3,
// cellprofiler/modules/identifyprimaryobjects.py `run`, `separate_neighboring_objects`, `get_maxima`,
// `filter_on_border`, `filter_on_size`, `calc_smoothing_filter_size`, `smooth_image`; threshold from
// cellprofiler/modules/threshold.py `get_threshold`, `get_global_threshold`, `apply_threshold`,
// `_correct_global_threshold`) with the settings pinned in the v1.1 spec ("Methods ▸ Cell segmentation"):
// advanced settings on; threshold Global / Otsu / two classes, smoothing scale 1.3488, correction factor 1,
// bounds 0–1, no log transform; declump by Intensity, dividing lines by Intensity, automatic smoothing filter
// and automatic maxima suppression, lower-resolution maxima on; fill holes after both thresholding and
// declumping; discard objects outside the diameter range; discard border objects (toggle).
// References: Carpenter A.E. et al. (2006) Genome Biology 7:R100; Otsu N. (1979).

/// Parameters of automatic cell segmentation. Diameters are in µm and converted to whole pixels per image, as
/// CellProfiler's typical-diameter setting is an integer pixel range.
public struct SegmentationParameters: Sendable, Codable, Equatable {
    /// Accepted nucleus diameters (CellProfiler "Typical diameter of objects": 8–40 µm in the pinned pipeline).
    public var nucleusDiameterMicrons: ClosedRange<Double> = 8...40
    /// The typical nucleus diameter of the preset (not used by the automatic pipeline; sets click defaults).
    public var typicalNucleusMicrons = 15.0
    /// Propagation regularisation λ (CellProfiler "Regularization factor", default 0.05).
    public var propagationLambda = 0.05
    /// Discard nuclei touching the image border (CellProfiler "Discard objects touching the border").
    public var discardBorderNuclei = true
    /// Largest distance from a click that a click-grown cell may reach (default 45 µm = 3 × 15 µm).
    public var maxClickRadiusMicrons = 45.0

    public init() {}

    /// The integer pixel diameter range (≥ 1) for a pixel size, rounded to nearest.
    public func nucleusDiameterPixels(pixelSizeMicrons: Double) -> ClosedRange<Int> {
        let size = pixelSizeMicrons > 0 && pixelSizeMicrons.isFinite ? pixelSizeMicrons : 1
        let lo = max(1, Int((nucleusDiameterMicrons.lowerBound / size).rounded()))
        let hi = max(lo, Int((nucleusDiameterMicrons.upperBound / size).rounded()))
        return lo...hi
    }
}

/// Everything the primary step produces. `uneditedLabels` are CellProfiler's `unedited_segmented` labels (the
/// watershed result before border and size filtering); IdentifySecondaryObjects seeds propagation with them so
/// that discarded border nuclei still claim their own territory.
public struct NucleiSegmentation: Sendable, Equatable {
    public let width: Int
    public let height: Int
    /// The accepted nuclei, ids 1…n in CellProfiler's label order.
    public let nuclei: [CellMask]
    /// Final label image (0 = background, otherwise the nucleus id).
    public let labels: [Int32]
    /// Watershed labels before border/size filtering (CellProfiler's numbering, not the nucleus ids).
    public let uneditedLabels: [Int32]
    /// The global Otsu threshold, in the units of the input image.
    public let threshold: Double

    static func empty(width: Int, height: Int) -> NucleiSegmentation {
        NucleiSegmentation(width: width, height: height, nuclei: [],
                           labels: [Int32](repeating: 0, count: width * height),
                           uneditedLabels: [Int32](repeating: 0, count: width * height), threshold: 0)
    }
}

public enum Segmentation {
    /// Nuclei from a nuclear-stain plane (raw values). See `segmentNuclei` for the full result.
    public static func nuclei(_ dapi: Image2D<Float>, pixelSizeMicrons: Double, _ p: SegmentationParameters,
                              isCancelled: () -> Bool) -> [CellMask] {
        segmentNuclei(dapi, pixelSizeMicrons: pixelSizeMicrons, p, isCancelled: isCancelled).nuclei
    }

    /// IdentifyPrimaryObjects. Works on the raw values: CellProfiler rescales intensities to 0–1 by the file's
    /// bit depth, and every step here is scale-equivariant (the Otsu histogram spans min…max, smoothing is
    /// linear, maxima and watershed depend on order only), so the result is the same; the 0–1 threshold bounds
    /// never bind because an Otsu threshold always lies within the data range. Returns an empty result when
    /// cancelled.
    public static func segmentNuclei(_ dapi: Image2D<Float>, pixelSizeMicrons: Double, _ p: SegmentationParameters,
                                     isCancelled: () -> Bool) -> NucleiSegmentation {
        let width = dapi.width, height = dapi.height
        guard width > 0, height > 0, !isCancelled() else { return .empty(width: width, height: height) }
        let image = SegImage(dapi)
        let diameters = p.nucleusDiameterPixels(pixelSizeMicrons: pixelSizeMicrons)
        let minD = diameters.lowerBound, maxD = diameters.upperBound

        // Threshold.get_threshold → get_global_threshold (Otsu) → _correct_global_threshold (×1, bounds) →
        // apply_threshold (smooth sigma = 1.3488 / 0.6744 / 2, then ≥ threshold).
        let threshold = SegOtsu.threshold(image.pixels) * 1.0
        let sigma = 1.3488 / 0.6744 / 2.0
        let smoothed = SegFilters.smoothWithMask(image, sigma: sigma)
        var binary = smoothed.pixels.map { $0 >= threshold }
        SegProfile.mark("nu.threshold+smooth")
        if isCancelled() { return .empty(width: width, height: height) }

        // Fill holes after thresholding: size_fn(size, is_foreground) = size < max_diameter²
        let maxHole = maxD * maxD
        binary = SegMorphology.fillHoles(binary, width: width, height: height, sizeFn: { size, _ in size < maxHole })
        let (labels, _) = SegLabeling.label(binary, width: width, height: height, eightConnected: true)
        SegProfile.mark("nu.fill+label")
        if isCancelled() { return .empty(width: width, height: height) }

        // separate_neighboring_objects: declump by intensity, dividing lines by intensity.
        let blurred = SegFilters.cellProfilerSmooth(image, filterSize: 2.35 * Double(minD) / 3.5)
        SegProfile.mark("nu.cpsmooth")
        let resizeFactor: Double
        let suppression: Double
        if minD > 10 {
            resizeFactor = 10.0 / Double(minD)
            suppression = 7
        } else {
            resizeFactor = 1.0
            suppression = Double(minD) / 1.5
        }
        let footprint = SegMorphology.diskOffsets(radius: max(1, suppression - 0.5))
        let maxima = getMaxima(blurred, labels: labels, footprint: footprint, resizeFactor: resizeFactor)
        if isCancelled() { return .empty(width: width, height: height) }
        let (markerLabels, markerCount) = SegLabeling.label(maxima, width: width, height: height, eightConnected: true)
        let watershedImage = image.pixels.map { 1 - $0 }
        var segmented = SegWatershed.watershed(image: watershedImage, markers: markerLabels.map { -$0 },
                                               mask: labels.map { $0 != 0 }, width: width, height: height,
                                               isCancelled: isCancelled).map { -$0 }
        if isCancelled() { return .empty(width: width, height: height) }
        let unedited = segmented
        SegProfile.mark("nu.watershed")

        // filter_on_border
        if p.discardBorderNuclei {
            var onBorder = Set<Int32>()
            for x in 0..<width {
                onBorder.insert(segmented[x])
                onBorder.insert(segmented[(height - 1) * width + x])
            }
            for y in 0..<height {
                onBorder.insert(segmented[y * width])
                onBorder.insert(segmented[y * width + width - 1])
            }
            onBorder.remove(0)
            if !onBorder.isEmpty {
                for i in 0..<segmented.count where onBorder.contains(segmented[i]) { segmented[i] = 0 }
            }
        }

        // filter_on_size (areas measured once, then too small and too large removed)
        var areas = [Int](repeating: 0, count: markerCount + 1)
        for l in segmented { areas[Int(l)] += 1 }
        let minArea = Double.pi * Double(minD * minD) / 4
        let maxArea = Double.pi * Double(maxD * maxD) / 4
        for i in 0..<segmented.count {
            let a = Double(areas[Int(segmented[i])])
            if a < minArea || a > maxArea { segmented[i] = 0 }
        }

        // Fill holes again after declumping, then relabel 1…n.
        segmented = SegMorphology.fillLabeledHoles(segmented, width: width, height: height)
        let (finalLabels, count) = SegLabeling.relabel(segmented)
        SegProfile.mark("nu.filters+fill+relabel")
        if isCancelled() { return .empty(width: width, height: height) }
        return NucleiSegmentation(width: width, height: height,
                                  nuclei: masks(from: finalLabels, count: count, width: width, height: height),
                                  labels: finalLabels, uneditedLabels: unedited, threshold: threshold)
    }

    /// `IdentifyPrimaryObjects.get_maxima` with `is_local_maximum`, optional low-resolution search
    /// (`map_coordinates` order 3 / order 0) and `binary_shrink`.
    static func getMaxima(_ image: SegImage, labels: [Int32], footprint: [(dy: Int, dx: Int)],
                          resizeFactor: Double) -> [Bool] {
        let width = image.width, height = image.height
        var binary: [Bool]
        if resizeFactor < 1.0 {
            let smallH = Int((Double(height) * resizeFactor).rounded(.up))
            let smallW = Int((Double(width) * resizeFactor).rounded(.up))
            let rows = (0..<smallH).map { Double($0) / resizeFactor }
            let cols = (0..<smallW).map { Double($0) / resizeFactor }
            SegProfile.mark("mx.begin")
            let resizedImage = SegSpline.sampleCubic(coefficients: SegSpline.splineFilter(image),
                                                     rowCoordinates: rows, columnCoordinates: cols)
            let resizedLabels = SegSpline.sampleNearest(labels, width: width, height: height,
                                                        rowCoordinates: rows, columnCoordinates: cols)
            SegProfile.mark("mx.downsample")
            var small = SegMorphology.isLocalMaximum(resizedImage.pixels, labels: resizedLabels,
                                                     width: smallW, height: smallH, footprint: footprint)
            for i in 0..<small.count where resizedImage.pixels[i] <= 0 { small[i] = false }
            SegProfile.mark("mx.localmax")
            // Back to full resolution: both axes use height / small height, as CellProfiler does.
            let inverse = Double(height) / Double(smallH)
            let upRows = (0..<height).map { Double($0) / inverse }
            let upCols = (0..<width).map { Double($0) / inverse }
            let asImage = SegImage(width: smallW, height: smallH, pixels: small.map { $0 ? 1.0 : 0.0 })
            binary = SegSpline.sampleCubicExceeds(coefficients: SegSpline.splineFilter(asImage),
                                                  rowCoordinates: upRows, columnCoordinates: upCols, threshold: 0.5)
        } else {
            binary = SegMorphology.isLocalMaximum(image.pixels, labels: labels, width: width, height: height,
                                                  footprint: footprint)
            for i in 0..<binary.count where image.pixels[i] <= 0 { binary[i] = false }
        }
        SegProfile.mark("mx.upsample")
        let shrunk = SegMorphology.binaryShrink(binary, width: width, height: height)
        SegProfile.mark("mx.shrink")
        return shrunk
    }

    /// One `CellMask` per label 1…count that occurs (label k → id k), in label order.
    static func masks(from labels: [Int32], count: Int, width: Int, height: Int) -> [CellMask] {
        guard count > 0 else { return [] }
        // Counting sort of pixel indices by label, then one image-sized mask per label.
        var starts = [Int](repeating: 0, count: count + 2)
        for l in labels where l > 0 && Int(l) <= count { starts[Int(l) + 1] += 1 }
        for k in 1..<starts.count { starts[k] += starts[k - 1] }
        var fill = starts
        var order = [Int32](repeating: 0, count: starts[count + 1])
        for i in 0..<labels.count {
            let l = Int(labels[i])
            guard l > 0 && l <= count else { continue }
            order[fill[l]] = Int32(i)
            fill[l] += 1
        }
        var result = [CellMask]()
        for k in 1...count where starts[k + 1] > starts[k] {
            var bits = [Bool](repeating: false, count: width * height)
            bits.withUnsafeMutableBufferPointer { b in
                for j in starts[k]..<starts[k + 1] { b[Int(order[j])] = true }
            }
            result.append(CellMask(id: k, width: width, height: height, bits: bits))
        }
        return result
    }
}
