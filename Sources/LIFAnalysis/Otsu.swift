// Two-class Otsu threshold exactly as CellProfiler 4.2.8 computes it: `Threshold.get_global_threshold`
// (cellprofiler/modules/threshold.py, BSD-3) calls `skimage.filters.threshold_otsu(image_data)` (scikit-image
// 0.18.3, BSD-3, `skimage/filters/thresholding.py`), which histograms with `skimage.exposure.histogram` →
// `numpy.histogram(values, bins=256, range=(min, max))` (NumPy, BSD-3). Otsu N. (1979) IEEE Trans. SMC 9:62–66.

enum SegOtsu {
    /// `threshold_otsu(values, nbins=256)` with CellProfiler's shortcuts: no values → 0, all values equal → that value.
    ///
    /// `float32`: the values are a float32 array (CellProfiler's images always are). NumPy 1.23's `histogram` then
    /// builds the edges with `linspace(min, max, 257, dtype=float32)` — computed in float64 (`asanyarray(min) * 1.0`
    /// promotes the float32 scalars) and stored as float32, last edge = max — and scikit-image's bin centres
    /// `(edges[:-1] + edges[1:]) / 2.` are float32 sums halved in float32. Binning compares the samples with those
    /// float32 edges, and the returned threshold is a float32 centre. Without `float32` everything is Double.
    static func threshold(_ values: [Double], nbins: Int = 256, float32: Bool = false) -> Double {
        guard let first = values.first else { return 0 }
        var lo = first, hi = first, allEqual = true
        for v in values {
            if v != first { allEqual = false }
            if v < lo { lo = v }
            if v > hi { hi = v }
        }
        if allEqual { return first }

        // numpy.linspace(lo, hi, nbins + 1)
        let delta = hi - lo
        let step = delta / Double(nbins)
        var edges = [Double](repeating: 0, count: nbins + 1)
        for k in 0...nbins {
            edges[k] = step == 0 ? Double(k) / Double(nbins) * delta + lo : Double(k) * step + lo
        }
        edges[nbins] = hi
        if float32 {
            for k in 0...nbins { edges[k] = Double(Float(edges[k])) }
        }

        // numpy.histogram, uniform-bins fast path (index estimate, then exact correction against the edges)
        let norm = Double(nbins) / delta
        var counts = [Double](repeating: 0, count: nbins)
        for v in values {
            var idx = Int((v - lo) * norm)
            if idx >= nbins { idx = nbins - 1 }
            if idx < 0 { idx = 0 }
            if v < edges[idx] { idx -= 1 }
            if idx != nbins - 1 && v >= edges[idx + 1] { idx += 1 }
            counts[idx] += 1
        }
        var centers = [Double](repeating: 0, count: nbins)
        for k in 0..<nbins {
            centers[k] = float32 ? Double((Float(edges[k]) + Float(edges[k + 1])) / 2) : (edges[k] + edges[k + 1]) / 2
        }
        return threshold(counts: counts, centers: centers)
    }

    /// The Otsu criterion of `threshold_otsu` on a histogram (float cumulative sums, first maximum wins).
    static func threshold(counts: [Double], centers: [Double]) -> Double {
        let n = counts.count
        guard n > 1 else { return centers.first ?? 0 }
        var weight1 = [Double](repeating: 0, count: n), mean1 = [Double](repeating: 0, count: n)
        var weight2 = [Double](repeating: 0, count: n), mean2 = [Double](repeating: 0, count: n)
        var w = 0.0, m = 0.0
        for k in 0..<n {
            w += counts[k]
            m += counts[k] * centers[k]
            weight1[k] = w
            mean1[k] = m / w
        }
        w = 0
        m = 0
        for k in stride(from: n - 1, through: 0, by: -1) {
            w += counts[k]
            m += counts[k] * centers[k]
            weight2[k] = w
            mean2[k] = m / w
        }
        var best = -Double.infinity, bestIndex = 0
        for k in 0..<(n - 1) {
            let d = mean1[k] - mean2[k + 1]
            let v = weight1[k] * weight2[k + 1] * (d * d)
            // numpy.argmax: the first maximum; a NaN would win, but both classes are never empty here
            if v > best || (v.isNaN && !best.isNaN) {
                best = v
                bestIndex = k
                if v.isNaN { break }
            }
        }
        return centers[bestIndex]
    }
}
