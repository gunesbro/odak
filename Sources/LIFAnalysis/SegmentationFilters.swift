// Numerical building blocks for cell segmentation, ported so that Odak reproduces CellProfiler 4.2.8 (which
// runs on SciPy / NumPy / scikit-image). Everything here is pure Swift and uses only IEEE-754 +, −, ×, ÷ and
// sqrt (correctly rounded everywhere), so Linux and macOS give bit-identical results. Internal API.
//
// Sources ported (all BSD-3-Clause unless noted):
// - SciPy 1.9.0 `scipy/ndimage/_filters.py` (`gaussian_filter`, `gaussian_filter1d`, `_gaussian_kernel1d`) and
//   `src/ni_filters.c` (`NI_Correlate1D`, symmetric-kernel branch, mode "constant").
// - SciPy 1.9.0 `scipy/ndimage/_interpolation.py` (`map_coordinates`, `spline_filter`) and `src/ni_splines.c`
//   (`get_spline_interpolation_weights`, `get_filter_poles`, `apply_filter`, `_init_causal_mirror`,
//   `_init_anticausal_mirror`), `src/ni_interpolation.c` (`map_coordinate`, `NI_GeometricTransform`).
// - centrosome 1.2.3 `centrosome/smooth.py` (`smooth_with_function_and_mask`).
// - CellProfiler 4.2.8 `cellprofiler/modules/identifyprimaryobjects.py` (`IdentifyPrimaryObjects.smooth_image`).
// - FreeBSD msun `e_exp.c` (`__ieee754_exp`; Sun Microsystems licence: "Permission to use, copy, modify, and
//   distribute this software is freely granted, provided that this notice is preserved.").

/// Deterministic elementary functions (no libm, so identical on every platform).
enum SegMath {
    /// `exp(x)`: a port of FreeBSD msun `__ieee754_exp` (≤ 1 ulp; copyright 1993 Sun Microsystems, Inc.,
    /// "Permission to use, copy, modify, and distribute this software is freely granted, provided that this
    /// notice is preserved.").
    static func exp(_ value: Double) -> Double {
        if value.isNaN { return value }
        if value > 709.782712893384 { return .infinity }
        if value < -745.1332191019411 { return 0 }
        let p1 = 1.66666666666666019037e-01, p2 = -2.77777777770155933842e-03
        let p3 = 6.61375632143793436117e-05, p4 = -1.65339022054652515390e-06
        let p5 = 4.13813679705723846039e-08
        let ln2Hi = 6.93147180369123816490e-01, ln2Lo = 1.90821492927058770002e-10
        let invLn2 = 1.44269504088896338700e+00
        var x = value
        let highWord = UInt32(truncatingIfNeeded: x.bitPattern >> 32)
        let negative = (highWord >> 31) & 1 == 1
        let hx = highWord & 0x7fff_ffff
        var k = 0
        var hi = 0.0, lo = 0.0
        if hx > 0x3fd6_2e42 {
            if hx < 0x3ff0_a2b2 {
                hi = negative ? x + ln2Hi : x - ln2Hi
                lo = negative ? -ln2Lo : ln2Lo
                k = negative ? -1 : 1
            } else {
                k = Int(invLn2 * x + (negative ? -0.5 : 0.5))
                let t = Double(k)
                hi = x - t * ln2Hi
                lo = t * ln2Lo
            }
            x = hi - lo
        } else if hx < 0x3e30_0000 {
            return 1 + x
        }
        let t = x * x
        let c = x - t * (p1 + t * (p2 + t * (p3 + t * (p4 + t * p5))))
        if k == 0 { return 1 - ((x * c) / (c - 2.0) - x) }
        let y = 1 - ((lo - (x * c) / (2.0 - c)) - hi)
        if k == 1024 { return y * 2.0 * 8.98846567431157953865e+307 }
        if k >= -1021 {
            return y * Double(bitPattern: UInt64(0x3ff + k) << 52)
        }
        return y * Double(bitPattern: UInt64(0x3ff + k + 1000) << 52) * 9.33263618503218878990e-302
    }

    /// `base^n` for n ≥ 0 by repeated squaring (stands in for libm `pow` in SciPy's spline initialisation).
    static func pow(_ base: Double, _ n: Int) -> Double {
        var result = 1.0, b = base, e = n
        while e > 0 {
            if e & 1 == 1 { result *= b }
            b *= b
            e >>= 1
        }
        return result
    }

    /// NumPy's pairwise summation (`pairwise_sum_DOUBLE`), the order `numpy.sum` uses for a contiguous array.
    static func pairwiseSum(_ a: [Double]) -> Double { pairwiseSum(a, 0, a.count) }

    private static func pairwiseSum(_ a: [Double], _ start: Int, _ n: Int) -> Double {
        if n < 8 {
            var res = 0.0
            for i in 0..<n { res += a[start + i] }
            return res
        } else if n <= 128 {
            var r = [Double](repeating: 0, count: 8)
            for j in 0..<8 { r[j] = a[start + j] }
            var i = 8
            while i < n - (n % 8) {
                for j in 0..<8 { r[j] += a[start + i + j] }
                i += 8
            }
            var res = ((r[0] + r[1]) + (r[2] + r[3])) + ((r[4] + r[5]) + (r[6] + r[7]))
            while i < n {
                res += a[start + i]
                i += 1
            }
            return res
        } else {
            var n2 = n / 2
            n2 -= n2 % 8
            return pairwiseSum(a, start, n2) + pairwiseSum(a, start + n2, n - n2)
        }
    }
}

/// A row-major image of doubles (rows = NumPy axis 0, columns = axis 1), the working type of the port.
struct SegImage: Sendable {
    var width: Int
    var height: Int
    var pixels: [Double]

    init(width: Int, height: Int, pixels: [Double]) {
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    init(width: Int, height: Int, repeating value: Double = 0) {
        self.init(width: width, height: height, pixels: [Double](repeating: value, count: width * height))
    }

    /// Rounds every sample to the nearest Float (a NumPy float32 array's storage).
    mutating func roundToFloat() {
        for i in 0..<pixels.count { pixels[i] = Double(Float(pixels[i])) }
    }

    init(_ image: Image2D<Float>) {
        self.init(width: image.width, height: image.height, pixels: image.pixels.map { Double($0) })
    }
}

enum SegFilters {
    /// `scipy.ndimage.correlate1d` with an odd, symmetric kernel and mode "constant" (cval 0): the symmetric
    /// branch of `NI_Correlate1D` — `out = in[0]·w[0] + Σ_{k=r…1} (in[−k] + in[k])·w[k]`, farthest pair first.
    /// `alongRows == false` filters along axis 0 (down the columns), `true` along axis 1 (across a row).
    /// Samples outside the image are 0, so `in[−k] + 0` is exact and the edge handling matches SciPy's.
    static func correlateSymmetric(_ image: SegImage, halfWeights w: [Double], alongRows: Bool) -> SegImage {
        let r = w.count - 1
        let width = image.width, height = image.height
        var out = SegImage(width: width, height: height)
        guard width > 0, height > 0 else { return out }
        image.pixels.withUnsafeBufferPointer { srcBuffer in
            out.pixels.withUnsafeMutableBufferPointer { dstBuffer in
                w.withUnsafeBufferPointer { wb in
                    guard let src = srcBuffer.baseAddress, let dst = dstBuffer.baseAddress, let wp = wb.baseAddress else { return }
                    if alongRows {
                        // Each row through a zero-padded line buffer.
                        let line = UnsafeMutablePointer<Double>.allocate(capacity: width + 2 * r)
                        defer { line.deallocate() }
                        line.initialize(repeating: 0, count: width + 2 * r)
                        for y in 0..<height {
                            let row = src + y * width
                            (line + r).update(from: row, count: width)
                            let o = dst + y * width
                            for x in 0..<width {
                                let c = line + r + x
                                var acc = c[0] * wp[0]
                                var k = r
                                while k >= 1 {
                                    acc += (c[-k] + c[k]) * wp[k]
                                    k -= 1
                                }
                                o[x] = acc
                            }
                        }
                    } else {
                        // Down the columns, a whole row at a time (same per-pixel arithmetic, cache friendly).
                        for y in 0..<height {
                            let o = dst + y * width
                            let center = src + y * width
                            for x in 0..<width { o[x] = center[x] * wp[0] }
                            var k = r
                            while k >= 1 {
                                let above = y - k >= 0 ? src + (y - k) * width : nil
                                let below = y + k < height ? src + (y + k) * width : nil
                                let wk = wp[k]
                                switch (above, below) {
                                case let (a?, b?):
                                    for x in 0..<width { o[x] += (a[x] + b[x]) * wk }
                                case let (a?, nil):
                                    for x in 0..<width { o[x] += (a[x] + 0) * wk }
                                case let (nil, b?):
                                    for x in 0..<width { o[x] += (0 + b[x]) * wk }
                                case (nil, nil):
                                    for x in 0..<width { o[x] += 0 * wk }
                                }
                                k -= 1
                            }
                        }
                    }
                }
            }
        }
        return out
    }

    /// The same filter applied to an all-ones image (the "bleed" of `smooth_with_function_and_mask` and the edge
    /// array of `smooth_image`), computed exactly but cheaply: every column of the vertical pass is identical,
    /// and rows whose vertical value is equal give identical horizontal results.
    static func correlateOnes(width: Int, height: Int, halfWeights w: [Double]) -> SegImage {
        guard width > 0, height > 0 else { return SegImage(width: width, height: height) }
        let column = correlateSymmetric(SegImage(width: 1, height: height, repeating: 1), halfWeights: w, alongRows: false)
        var out = SegImage(width: width, height: height)
        var cache = [Double: [Double]]()
        for y in 0..<height {
            let v = column.pixels[y]
            let row: [Double]
            if let cached = cache[v] {
                row = cached
            } else {
                row = correlateSymmetric(SegImage(width: width, height: 1, repeating: v), halfWeights: w, alongRows: true).pixels
                cache[v] = row
            }
            out.pixels.replaceSubrange((y * width)..<((y + 1) * width), with: row)
        }
        return out
    }

    /// The normalised kernel of `scipy.ndimage._gaussian_kernel1d(sigma, 0, radius)` as half weights
    /// (index = distance from the centre), radius `int(truncate·sigma + 0.5)` with truncate = 4.
    static func scipyGaussianHalfKernel(sigma: Double, truncate: Double = 4.0) -> [Double] {
        let radius = Int(truncate * sigma + 0.5)
        let sigma2 = sigma * sigma
        let factor = -0.5 / sigma2
        var phi = [Double]()
        phi.reserveCapacity(2 * radius + 1)
        for x in -radius...radius { phi.append(SegMath.exp(factor * Double(x * x))) }
        let sum = SegMath.pairwiseSum(phi)
        return (0...radius).map { phi[radius + $0] / sum }
    }

    /// `scipy.ndimage.gaussian_filter(image, sigma, mode="constant", cval=0)` (axis 0, then axis 1). With
    /// `float32`, the input is a float32 array: SciPy writes each axis pass into a float32 output, so every pass is
    /// rounded to Float.
    static func scipyGaussian(_ image: SegImage, sigma: Double, float32: Bool = false) -> SegImage {
        guard sigma > 1e-15 else { return image }
        let w = scipyGaussianHalfKernel(sigma: sigma)
        var vertical = correlateSymmetric(image, halfWeights: w, alongRows: false)
        if float32 { vertical.roundToFloat() }
        var out = correlateSymmetric(vertical, halfWeights: w, alongRows: true)
        if float32 { out.roundToFloat() }
        return out
    }

    /// centrosome `smooth.smooth_with_function_and_mask` with an all-true mask and the Gaussian above:
    /// `gaussian(image) / (gaussian(ones) + eps)`. This is how CellProfiler's `Threshold.apply_threshold`
    /// (threshold smoothing scale 1.3488 → sigma 1) and `Smooth` (Gaussian Filter) smooth an image.
    /// With `float32` the image is CellProfiler's float32 array: the Gaussian's passes are rounded to Float (the
    /// division by the float64 bleed is not).
    static func smoothWithMask(_ image: SegImage, sigma: Double, float32: Bool = false) -> SegImage {
        guard sigma > 1e-15 else {
            // gaussian_filter is the identity here: image / (1 + eps)
            var out = image
            for i in 0..<out.pixels.count { out.pixels[i] = image.pixels[i] / (1 + Double.ulpOfOne) }
            return out
        }
        var out = scipyGaussian(image, sigma: sigma, float32: float32)
        let bleed = correlateOnes(width: image.width, height: image.height,
                                  halfWeights: scipyGaussianHalfKernel(sigma: sigma))
        let eps = Double.ulpOfOne
        out.pixels.withUnsafeMutableBufferPointer { o in
            bleed.pixels.withUnsafeBufferPointer { b in
                for i in 0..<o.count { o[i] = o[i] / (b[i] + eps) }
            }
        }
        return out
    }

    /// `IdentifyPrimaryObjects.smooth_image` (CellProfiler 4.2.8) with an all-true mask: an unnormalised
    /// Gaussian of sigma `filterSize / 2.35`, truncated at `max(int(filterSize / 2), 1)`, applied with
    /// `convolve1d(mode="constant")` along axis 0 then 1, divided by the same filter applied to the mask.
    /// With `float32` the image is CellProfiler's float32 array: each `convolve1d` pass writes a float32 output and the
    /// quotient is stored back into a float32 array, so all three are rounded to Float.
    static func cellProfilerSmooth(_ image: SegImage, filterSize: Double, float32: Bool = false) -> SegImage {
        guard filterSize != 0 else { return image }
        let sigma = filterSize / 2.35
        let half = max(Int(filterSize / 2.0), 1)
        let norm = 1 / (2.0 * Double.pi).squareRoot() / sigma
        let w = (0...half).map { k in norm * SegMath.exp(-0.5 * Double(k * k) / (sigma * sigma)) }
        func filter(_ x: SegImage) -> SegImage {
            var vertical = correlateSymmetric(x, halfWeights: w, alongRows: false)
            if float32 { vertical.roundToFloat() }
            var out = correlateSymmetric(vertical, halfWeights: w, alongRows: true)
            if float32 { out.roundToFloat() }
            return out
        }
        let edge = correlateOnes(width: image.width, height: image.height, halfWeights: w)
        var out = filter(image)
        out.pixels.withUnsafeMutableBufferPointer { o in
            edge.pixels.withUnsafeBufferPointer { e in
                for i in 0..<o.count { o[i] /= e[i] }
            }
        }
        if float32 { out.roundToFloat() }
        return out
    }
}

/// `scipy.ndimage.map_coordinates` (SciPy 1.9.0) for the two cases `IdentifyPrimaryObjects.get_maxima` uses:
/// order 3 with spline prefiltering and order 0, both with mode "constant" (cval 0) on a regular grid.
enum SegSpline {
    private static let pole = -0.267949192431122706472553658494127633  // sqrt(3) − 2

    /// `spline_filter(input, order=3, mode="constant")`: `spline_filter1d` along axis 0 then axis 1; mode
    /// "constant" prefilters with mirror boundary initialisation (`_init_causal_mirror`, `_init_anticausal_mirror`).
    static func splineFilter(_ image: SegImage) -> SegImage {
        var out = image
        let width = image.width, height = image.height
        let z = pole
        let gain = (1.0 - z) * (1.0 - 1.0 / z)
        out.pixels.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            // Axis 0 (down the columns), all columns at once row by row — per column the same operations, in the
            // same order, as SciPy's line-by-line filter.
            if height > 1 {
                let n = height
                let zn1 = SegMath.pow(z, n - 1)
                for i in 0..<(n * width) { base[i] *= gain }
                let row = { (r: Int) in base + r * width }
                // _init_causal_mirror
                let c0 = row(0), last = row(n - 1)
                for x in 0..<width { c0[x] = c0[x] + zn1 * last[x] }
                var zi = z
                var i = 1
                while i < n - 1 {
                    let ci = row(i), cm = row(n - 1 - i)
                    for x in 0..<width { c0[x] += zi * (ci[x] + zn1 * cm[x]) }
                    zi *= z
                    i += 1
                }
                let denominator = 1 - zn1 * zn1
                for x in 0..<width { c0[x] /= denominator }
                for r in 1..<n {
                    let cr = row(r), cp = row(r - 1)
                    for x in 0..<width { cr[x] += z * cp[x] }
                }
                // _init_anticausal_mirror
                let before = row(n - 2)
                for x in 0..<width { last[x] = (z * before[x] + last[x]) * z / (z * z - 1) }
                var r = n - 2
                while r >= 0 {
                    let cr = row(r), cn = row(r + 1)
                    for x in 0..<width { cr[x] = z * (cn[x] - cr[x]) }
                    r -= 1
                }
            }
            // Axis 1 (along each row).
            if width > 1 {
                let n = width
                let zn1 = SegMath.pow(z, n - 1)
                for y in 0..<height {
                    let c = base + y * width
                    for i in 0..<n { c[i] *= gain }
                    var zi = z
                    c[0] = c[0] + zn1 * c[n - 1]
                    var i = 1
                    while i < n - 1 {
                        c[0] += zi * (c[i] + zn1 * c[n - 1 - i])
                        zi *= z
                        i += 1
                    }
                    c[0] /= 1 - zn1 * zn1
                    for i in 1..<n { c[i] += z * c[i - 1] }
                    c[n - 1] = (z * c[n - 2] + c[n - 1]) * z / (z * z - 1)
                    var k = n - 2
                    while k >= 0 {
                        c[k] = z * (c[k + 1] - c[k])
                        k -= 1
                    }
                }
            }
        }
        return out
    }

    /// `map_coordinate(idx, len, NI_EXTEND_MIRROR)` for an integer index.
    @inline(__always)
    static func mirror(_ index: Int, _ length: Int) -> Int {
        if length <= 1 { return 0 }
        var v = index
        let sz2 = 2 * length - 2
        if v < 0 {
            v = sz2 * (-v / sz2) + v
            v = v <= 1 - length ? v + sz2 : -v
        } else if v > length - 1 {
            v -= sz2 * (v / sz2)
            if v >= length { v = sz2 - v }
        }
        return v
    }

    /// Cubic B-spline weights of `get_spline_interpolation_weights(x, 3)`.
    @inline(__always)
    static func cubicWeights(_ coordinate: Double) -> (Double, Double, Double, Double) {
        let x = coordinate - coordinate.rounded(.down)
        let y = x, z = 1.0 - x
        let w1 = (y * y * (y - 2.0) * 3.0 + 4.0) / 6.0
        let w2 = (z * z * (z - 2.0) * 3.0 + 4.0) / 6.0
        let w0 = z * z * z / 6.0
        var w3 = 1.0
        w3 -= w0
        w3 -= w1
        w3 -= w2
        return (w0, w1, w2, w3)
    }

    /// `map_coordinates(input, [rows ⊗ cols], order=3, mode="constant")` sampled at every
    /// (rowCoordinates[i], columnCoordinates[j]); the prefiltered coefficients are passed in.
    static func sampleCubic(coefficients: SegImage, rowCoordinates: [Double], columnCoordinates: [Double]) -> SegImage {
        let inH = coefficients.height, inW = coefficients.width
        var out = SegImage(width: columnCoordinates.count, height: rowCoordinates.count)
        // Per-axis: is the coordinate inside [0, len − 1], the four source indices and weights.
        func axis(_ coords: [Double], _ length: Int) -> [(inside: Bool, idx: (Int, Int, Int, Int), w: (Double, Double, Double, Double))] {
            coords.map { cc in
                if cc < 0 || cc > Double(length - 1) { return (false, (0, 0, 0, 0), (0, 0, 0, 0)) }
                let start = Int(cc.rounded(.down)) - 1
                let idx = (mirror(start, length), mirror(start + 1, length), mirror(start + 2, length), mirror(start + 3, length))
                return (true, idx, cubicWeights(cc))
            }
        }
        let rows = axis(rowCoordinates, inH)
        let cols = axis(columnCoordinates, inW)
        var colIdx = [Int](repeating: 0, count: 4 * cols.count)
        var colW = [Double](repeating: 0, count: 4 * cols.count)
        for (j, c) in cols.enumerated() {
            colIdx[4 * j] = c.idx.0; colIdx[4 * j + 1] = c.idx.1; colIdx[4 * j + 2] = c.idx.2; colIdx[4 * j + 3] = c.idx.3
            colW[4 * j] = c.w.0; colW[4 * j + 1] = c.w.1; colW[4 * j + 2] = c.w.2; colW[4 * j + 3] = c.w.3
        }
        for (i, r) in rows.enumerated() where r.inside {
            let ri = [r.idx.0, r.idx.1, r.idx.2, r.idx.3]
            let rw = [r.w.0, r.w.1, r.w.2, r.w.3]
            for j in 0..<cols.count where cols[j].inside {
                var t = 0.0
                for a in 0..<4 {
                    let rowBase = ri[a] * inW
                    for b in 0..<4 {
                        t += coefficients.pixels[rowBase + colIdx[4 * j + b]] * rw[a] * colW[4 * j + b]
                    }
                }
                out.pixels[i * out.width + j] = t
            }
        }
        return out
    }

    /// `sampleCubic(...).pixels.map { $0 > threshold }` for coefficients whose interpolated values are convex
    /// combinations (B-spline weights are ≥ 0 and sum to 1): a point whose 4×4 support has no coefficient above
    /// `threshold − 0.01` cannot exceed `threshold`, so only supports that do are evaluated (same arithmetic).
    static func sampleCubicExceeds(coefficients: SegImage, rowCoordinates: [Double], columnCoordinates: [Double],
                                   threshold: Double) -> [Bool] {
        let inH = coefficients.height, inW = coefficients.width
        let outW = columnCoordinates.count
        var out = [Bool](repeating: false, count: rowCoordinates.count * outW)
        let hot = coefficients.pixels.map { $0 > threshold - 0.01 }
        var rowHot = [Bool](repeating: false, count: inH)
        for y in 0..<inH { for x in 0..<inW where hot[y * inW + x] { rowHot[y] = true } }
        func axis(_ coords: [Double], _ length: Int) -> [(inside: Bool, idx: [Int], w: [Double])] {
            coords.map { cc in
                if cc < 0 || cc > Double(length - 1) { return (false, [], []) }
                let start = Int(cc.rounded(.down)) - 1
                let w = cubicWeights(cc)
                return (true, (0..<4).map { mirror(start + $0, length) }, [w.0, w.1, w.2, w.3])
            }
        }
        let rows = axis(rowCoordinates, inH)
        let cols = axis(columnCoordinates, inW)
        for (i, r) in rows.enumerated() where r.inside {
            guard r.idx.contains(where: { rowHot[$0] }) else { continue }
            for (j, c) in cols.enumerated() where c.inside {
                var anyHot = false
                for a in 0..<4 where !anyHot {
                    let base = r.idx[a] * inW
                    for b in 0..<4 where hot[base + c.idx[b]] { anyHot = true }
                }
                guard anyHot else { continue }
                var t = 0.0
                for a in 0..<4 {
                    let base = r.idx[a] * inW
                    for b in 0..<4 { t += coefficients.pixels[base + c.idx[b]] * r.w[a] * c.w[b] }
                }
                out[i * outW + j] = t > threshold
            }
        }
        return out
    }

    /// `map_coordinates(labels, [rows ⊗ cols], order=0, mode="constant")`: nearest sample `floor(c + 0.5)`,
    /// 0 outside `[0, len − 1]`.
    static func sampleNearest(_ labels: [Int32], width: Int, height: Int,
                              rowCoordinates: [Double], columnCoordinates: [Double]) -> [Int32] {
        func axis(_ coords: [Double], _ length: Int) -> [Int] {
            coords.map { cc in
                if cc < 0 || cc > Double(length - 1) { return -1 }
                return mirror(Int((cc + 0.5).rounded(.down)), length)
            }
        }
        let rows = axis(rowCoordinates, height)
        let cols = axis(columnCoordinates, width)
        var out = [Int32](repeating: 0, count: rows.count * cols.count)
        for (i, r) in rows.enumerated() where r >= 0 {
            for (j, c) in cols.enumerated() where c >= 0 {
                out[i * cols.count + j] = labels[r * width + c]
            }
        }
        return out
    }
}
