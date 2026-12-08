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

import LIFKit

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

    /// Lossy decoding (sidecar rule): missing, unreadable or invalid values fall back to the defaults, unknown
    /// keys are ignored.
    public init(from decoder: Decoder) throws {
        let d = SegmentationParameters()
        guard let c = try? decoder.container(keyedBy: CodingKeys.self) else {
            self = d
            return
        }
        func finite(_ key: CodingKeys, _ fallback: Double, positive: Bool = false) -> Double {
            guard let v = (try? c.decodeIfPresent(Double.self, forKey: key)) ?? nil, v.isFinite,
                  !positive || v > 0 else { return fallback }
            return v
        }
        if let range = (try? c.decodeIfPresent(ClosedRange<Double>.self, forKey: .nucleusDiameterMicrons)) ?? nil,
           range.lowerBound.isFinite, range.upperBound.isFinite, range.lowerBound > 0 {
            nucleusDiameterMicrons = range
        } else {
            nucleusDiameterMicrons = d.nucleusDiameterMicrons
        }
        typicalNucleusMicrons = finite(.typicalNucleusMicrons, d.typicalNucleusMicrons, positive: true)
        propagationLambda = finite(.propagationLambda, d.propagationLambda)
        if propagationLambda < 0 { propagationLambda = d.propagationLambda }
        discardBorderNuclei = ((try? c.decodeIfPresent(Bool.self, forKey: .discardBorderNuclei)) ?? nil)
            ?? d.discardBorderNuclei
        maxClickRadiusMicrons = finite(.maxClickRadiusMicrons, d.maxClickRadiusMicrons, positive: true)
    }

    private enum CodingKeys: String, CodingKey {
        case nucleusDiameterMicrons, typicalNucleusMicrons, propagationLambda, discardBorderNuclei, maxClickRadiusMicrons
    }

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
    /// The global Otsu threshold, in the units of the input image (raw values; with `rawMaximum` it is computed on
    /// the rescaled image and multiplied back by `rawMaximum` for display).
    public let threshold: Double
    /// True when `isCancelled` stopped the run: everything else is empty and the result must be discarded
    /// (it does not mean "no nuclei").
    public let wasCancelled: Bool

    /// Only the segmentation itself builds these (keeps masks, label images and flags consistent).
    init(width: Int, height: Int, nuclei: [CellMask], labels: [Int32], uneditedLabels: [Int32],
                threshold: Double, wasCancelled: Bool = false) {
        self.width = width
        self.height = height
        self.nuclei = nuclei
        self.labels = labels
        self.uneditedLabels = uneditedLabels
        self.threshold = threshold
        self.wasCancelled = wasCancelled
    }

    /// An image without nuclei (not cancelled).
    static func empty(width: Int, height: Int) -> NucleiSegmentation {
        NucleiSegmentation(width: width, height: height, nuclei: [],
                           labels: [Int32](repeating: 0, count: width * height),
                           uneditedLabels: [Int32](repeating: 0, count: width * height), threshold: 0)
    }

    static func cancelled(width: Int, height: Int) -> NucleiSegmentation {
        NucleiSegmentation(width: width, height: height, nuclei: [], labels: [], uneditedLabels: [], threshold: 0,
                           wasCancelled: true)
    }
}

/// Cells from `Segmentation.cells` / `cells(seededBy:)` / `cellFromClick`.
public struct CellSegmentation: Sendable, Equatable {
    public let cells: [CellMask]
    /// True when `isCancelled` stopped the run: `cells` is empty and the result must be discarded (it does not
    /// mean "no cells").
    public let wasCancelled: Bool

    public init(cells: [CellMask], wasCancelled: Bool = false) {
        self.cells = cells
        self.wasCancelled = wasCancelled
    }

    static let cancelled = CellSegmentation(cells: [], wasCancelled: true)
}

public enum Segmentation {
    /// IdentifyPrimaryObjects on a nuclear-stain plane. Pass the result to `cells(nuclei:…)` for
    /// CellProfiler-equivalent cells. A cancelled run has `wasCancelled == true`.
    ///
    /// - Parameter rawMaximum: the full scale CellProfiler divides by when it loads the file (Bio-Formats:
    ///   255 for 8-bit, 65535 for 16-bit samples). When given, the plane is rescaled exactly as CellProfiler loads
    ///   it (`Float(raw) / Float(rawMaximum)`) and every intermediate CellProfiler holds in a float32 array is
    ///   rounded to Float: the threshold smoothing's Gaussian passes, the declumping blur (`smooth_image`: both
    ///   `convolve1d` passes and the quotient), the low-resolution maxima image (`map_coordinates` writes float32)
    ///   and the watershed image `1 − image`. This matters where the image has flat regions: on saturated DAPI the
    ///   float32 rounding turns near-equal blurred values into exact ties, which changes the local maxima (seeds)
    ///   and so the declumping (the `real8-clump` validation fixture: 18 nuclei in CellProfiler,
    ///   16 without it).
    ///   nil: the raw values in Double throughout (equal to CellProfiler only where no such ties occur).
    public static func nuclei(_ dapi: Image2D<Float>, pixelSizeMicrons: Double, _ p: SegmentationParameters,
                              rawMaximum: Double? = nil, isCancelled: () -> Bool) -> NucleiSegmentation {
        HeavyWorkProbe.note("segment nuclei")
        let width = dapi.width, height = dapi.height
        guard !isCancelled() else { return .cancelled(width: width, height: height) }
        guard width > 0, height > 0 else { return .empty(width: width, height: height) }
        let float32 = rawMaximum != nil
        var image = SegImage(dapi)
        if let m = rawMaximum {
            let scale = Float(m)
            image.pixels = dapi.pixels.map { Double($0 / scale) }
        }
        let diameters = p.nucleusDiameterPixels(pixelSizeMicrons: pixelSizeMicrons)
        let minD = diameters.lowerBound, maxD = diameters.upperBound

        // Threshold.get_threshold → get_global_threshold (Otsu) → _correct_global_threshold (×1, bounds) →
        // apply_threshold (smooth sigma = 1.3488 / 0.6744 / 2, then ≥ threshold).
        let threshold = SegOtsu.threshold(image.pixels) * 1.0
        let sigma = 1.3488 / 0.6744 / 2.0
        let smoothed = SegFilters.smoothWithMask(image, sigma: sigma, float32: float32)
        var binary = smoothed.pixels.map { $0 >= threshold }
        if isCancelled() { return .cancelled(width: width, height: height) }

        // Fill holes after thresholding: size_fn(size, is_foreground) = size < max_diameter²
        let maxHole = maxD * maxD
        binary = SegMorphology.fillHoles(binary, width: width, height: height, sizeFn: { size, _ in size < maxHole })
        let (labels, _) = SegLabeling.label(binary, width: width, height: height, eightConnected: true)
        if isCancelled() { return .cancelled(width: width, height: height) }

        // separate_neighboring_objects: declump by intensity, dividing lines by intensity.
        let blurred = SegFilters.cellProfilerSmooth(image, filterSize: 2.35 * Double(minD) / 3.5, float32: float32)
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
        let maxima = getMaxima(blurred, labels: labels, footprint: footprint, resizeFactor: resizeFactor,
                               float32: float32)
        if isCancelled() { return .cancelled(width: width, height: height) }
        let (markerLabels, markerCount) = SegLabeling.label(maxima, width: width, height: height, eightConnected: true)
        let watershedImage = float32 ? image.pixels.map { Double(Float(1) - Float($0)) } : image.pixels.map { 1 - $0 }
        var segmented = SegWatershed.watershed(image: watershedImage, markers: markerLabels.map { -$0 },
                                               mask: labels.map { $0 != 0 }, width: width, height: height,
                                               isCancelled: isCancelled).map { -$0 }
        if isCancelled() { return .cancelled(width: width, height: height) }
        let unedited = segmented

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
        if isCancelled() { return .cancelled(width: width, height: height) }
        return NucleiSegmentation(width: width, height: height,
                                  nuclei: masks(from: finalLabels, count: count, width: width, height: height),
                                  labels: finalLabels, uneditedLabels: unedited, threshold: threshold * (rawMaximum ?? 1))
    }

    /// `IdentifyPrimaryObjects.get_maxima` with `is_local_maximum`, optional low-resolution search
    /// (`map_coordinates` order 3 / order 0) and `binary_shrink`.
    static func getMaxima(_ image: SegImage, labels: [Int32], footprint: [(dy: Int, dx: Int)],
                          resizeFactor: Double, float32: Bool = false) -> [Bool] {
        let width = image.width, height = image.height
        var binary: [Bool]
        if resizeFactor < 1.0 {
            let smallH = Int((Double(height) * resizeFactor).rounded(.up))
            let smallW = Int((Double(width) * resizeFactor).rounded(.up))
            let rows = (0..<smallH).map { Double($0) / resizeFactor }
            let cols = (0..<smallW).map { Double($0) / resizeFactor }
            var resizedImage = SegSpline.sampleCubic(coefficients: SegSpline.splineFilter(image),
                                                     rowCoordinates: rows, columnCoordinates: cols)
            // map_coordinates writes into an array of the input's dtype (float32 in CellProfiler).
            if float32 { resizedImage.roundToFloat() }
            let resizedLabels = SegSpline.sampleNearest(labels, width: width, height: height,
                                                        rowCoordinates: rows, columnCoordinates: cols)
            var small = SegMorphology.isLocalMaximum(resizedImage.pixels, labels: resizedLabels,
                                                     width: smallW, height: smallH, footprint: footprint)
            for i in 0..<small.count where resizedImage.pixels[i] <= 0 { small[i] = false }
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
        return SegMorphology.binaryShrink(binary, width: width, height: height)
    }

    /// One `CellMask` per label 1…count that occurs (label k → id k), in label order; each stores only its
    /// bounding box. O(pixels + Σ box areas).
    static func masks(from labels: [Int32], count: Int, width: Int, height: Int) -> [CellMask] {
        guard count > 0 else { return [] }
        var minX = [Int](repeating: Int.max, count: count + 1), minY = minX
        var maxX = [Int](repeating: -1, count: count + 1), maxY = maxX
        labels.withUnsafeBufferPointer { lab in
            for y in 0..<height {
                let row = y * width
                for x in 0..<width {
                    let l = Int(lab[row + x])
                    guard l > 0 && l <= count else { continue }
                    if x < minX[l] { minX[l] = x }
                    if x > maxX[l] { maxX[l] = x }
                    if y < minY[l] { minY[l] = y }
                    maxY[l] = y
                }
            }
        }
        var result = [CellMask]()
        for k in 1...count where maxX[k] >= 0 {
            let box = PixelRect(minX: minX[k], minY: minY[k], maxX: maxX[k] + 1, maxY: maxY[k] + 1)
            var local = [Bool](repeating: false, count: box.width * box.height)
            let label = Int32(k)
            for y in box.minY..<box.maxY {
                let row = y * width, localRow = (y - box.minY) * box.width - box.minX
                for x in box.minX..<box.maxX where labels[row + x] == label { local[localRow + x] = true }
            }
            result.append(CellMask(id: k, width: width, height: height, bounds: box, localBits: local))
        }
        return result
    }
}
