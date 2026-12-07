/// ImageJ's `Process ▸ Filters ▸ Gaussian Blur…` on a 32-bit image (ImageJ 1.54f
/// `ij/plugin/filter/GaussianBlur.java`, public domain), ported operation by operation in Float/Double exactly
/// where ImageJ uses float/double, so results are bit-identical to ImageJ (and identical on Linux and macOS).
///
/// Ported semantics (line numbers refer to GaussianBlur.java @ 1.54f):
/// - `run` (l. 132): "scaled" sigma → pixels: σx = σ / pixelWidth, σy = σ / pixelHeight; accuracy **0.0002** for
///   16-bit and float images (0.002 only for 8-bit and RGB). The auto-QC macro converts to 32-bit first → 0.0002.
/// - `blurFloat` (l. 205): x direction first, then y; a direction with σ ≤ 0 is skipped.
/// - `blur1Direction` (l. 222): σ > 2·4 + 0.5 → downscale by ⌊σ/4⌋, blur with σ' = √(σ²/r² − 1/3 − 1/4), upscale
///   (`downscaleLine`, `upscaleLine`, `makeDownscaleKernel`, `makeUpscaleKernel`); the kernel's maximum radius is the
///   (downscaled) line length.
/// - `makeGaussianKernel` (l. 536): kRadius = ⌈σ·√(−2 ln accuracy)⌉ + 1, capped at max(maxRadius, 50); the tail is
///   replaced by a parabola with a smooth 1st derivative ("edge correction"); normalised by the kernel sum (or
///   σ√(2π) when capped); `kernel[1]` holds the running sum of the remaining tail.
/// - `convolveLine` (l. 466): out-of-line pixels are the edge pixels — added via the running tail sums.
public enum GaussianBlur {
    /// ImageJ's accuracy for float and 16-bit images (`GaussianBlur.run`).
    public static let floatAccuracy = 0.0002

    /// Blurs `image` in place (32-bit semantics). σ in pixels.
    /// - Returns: false if cancelled (the image is then partially blurred and must be discarded).
    @discardableResult
    public static func blur(_ image: inout Image2D<Float>, sigmaX: Double, sigmaY: Double,
                            accuracy: Double = floatAccuracy, isCancelled: () -> Bool = { false }) -> Bool {
        let w = image.width, h = image.height
        guard w > 0, h > 0 else { return true }
        return image.pixels.withUnsafeMutableBufferPointer { px -> Bool in
            if sigmaX > 0 {
                if !blur1Direction(px, width: w, height: h, sigma: sigmaX, accuracy: accuracy, xDirection: true,
                                   isCancelled: isCancelled) { return false }
            }
            if isCancelled() { return false }
            if sigmaY > 0 {
                if !blur1Direction(px, width: w, height: h, sigma: sigmaY, accuracy: accuracy, xDirection: false,
                                   isCancelled: isCancelled) { return false }
            }
            return true
        }
    }

    /// `blur1Direction` for the whole image (no ROI: every line is read and written in full).
    static func blur1Direction(_ pixels: UnsafeMutableBufferPointer<Float>, width: Int, height: Int, sigma: Double,
                               accuracy: Double, xDirection: Bool, isCancelled: () -> Bool) -> Bool {
        let upscaleKRadius = 2
        let minDownscaledSigma = 4.0
        let length = xDirection ? width : height
        let pointInc = xDirection ? 1 : width
        let lineInc = xDirection ? width : 1
        let lines = xDirection ? height : width
        let writeFrom = 0, writeTo = length
        let doDownscaling = sigma > 2 * minDownscaledSigma + 0.5
        // Java: Math.min((int)Math.floor(sigma/4), length) — the cast saturates, so clamp before converting.
        let reduceBy = doDownscaling ? min(javaInt((sigma / minDownscaledSigma).rounded(.down)), length) : 1
        let sigmaGauss = doDownscaling
            ? (sigma * sigma / Double(reduceBy * reduceBy) - 1.0 / 3.0 - 1.0 / 4.0).squareRoot()
            : sigma
        let maxLength = doDownscaling
            ? (length + reduceBy - 1) / reduceBy + 2 * (upscaleKRadius + 1)
            : length
        let (kern, kernSum) = makeGaussianKernel(sigma: sigmaGauss, accuracy: accuracy, maxRadius: maxLength)
        let kRadius = kern.count * reduceBy
        let readFrom = (writeFrom - kRadius < 0) ? 0 : writeFrom - kRadius
        let readTo = (writeTo + kRadius > length) ? length : writeTo + kRadius
        let newLength = doDownscaling
            ? (readTo - readFrom + reduceBy - 1) / reduceBy + 2 * (upscaleKRadius + 1)
            : length
        let unscaled0 = readFrom - (upscaleKRadius + 1) * reduceBy
        let downscaleKernel = doDownscaling ? makeDownscaleKernel(reduceBy) : []
        let upscaleKernel = doDownscaling ? makeUpscaleKernel(reduceBy) : []
        var cache1 = [Float](repeating: 0, count: newLength)
        var cache2 = [Float](repeating: 0, count: doDownscaling ? newLength : 0)
        for line in 0..<lines {
            if line & 0x1f == 0 && isCancelled() { return false }
            let pixel0 = line * lineInc
            if doDownscaling {
                downscaleLine(pixels, &cache1, downscaleKernel, reduceBy: reduceBy, pixel0: pixel0,
                              unscaled0: unscaled0, length: length, pointInc: pointInc, newLength: newLength)
                cache2.withUnsafeMutableBufferPointer { c2 in
                    convolveLine(cache1, c2, kern, kernSum, readFrom: 0, readTo: newLength, writeFrom: 1,
                                 writeTo: newLength - 1, point0: 0, pointInc: 1)
                }
                upscaleLine(cache2, pixels, upscaleKernel, reduceBy: reduceBy, pixel0: pixel0, unscaled0: unscaled0,
                            writeFrom: writeFrom, writeTo: writeTo, pointInc: pointInc)
            } else {
                var p = pixel0 + readFrom * pointInc
                for i in readFrom..<readTo {
                    cache1[i] = pixels[p]
                    p += pointInc
                }
                convolveLine(cache1, pixels, kern, kernSum, readFrom: readFrom, readTo: readTo, writeFrom: writeFrom,
                             writeTo: writeTo, point0: pixel0, pointInc: pointInc)
            }
        }
        return true
    }

    static func downscaleLine(_ pixels: UnsafeMutableBufferPointer<Float>, _ cache: inout [Float], _ kernel: [Float],
                              reduceBy: Int, pixel0: Int, unscaled0: Int, length: Int, pointInc: Int, newLength: Int) {
        var p = pixel0 + pointInc * (unscaled0 - reduceBy * 3 / 2)
        let pLast = pixel0 + pointInc * (length - 1)
        for xout in -1...newLength {
            var sum0: Float = 0, sum1: Float = 0, sum2: Float = 0
            for x in 0..<reduceBy {
                let v = pixels[p < pixel0 ? pixel0 : (p > pLast ? pLast : p)]
                sum0 += v * kernel[x + 2 * reduceBy]
                sum1 += v * kernel[x + reduceBy]
                sum2 += v * kernel[x]
                p += pointInc
            }
            if xout > 0 { cache[xout - 1] += sum0 }
            if xout >= 0 && xout < newLength { cache[xout] += sum1 }
            if xout + 1 < newLength { cache[xout + 1] = sum2 }
        }
    }

    static func makeDownscaleKernel(_ unitLength: Int) -> [Float] {
        let mid = unitLength * 3 / 2
        var kernel = [Float](repeating: 0, count: 3 * unitLength)
        for i in 0...(unitLength / 2) {
            let x = Double(i) / Double(unitLength)
            let v = Float((0.75 - x * x) / Double(unitLength))
            kernel[mid - i] = v
            kernel[mid + i] = v
        }
        var i = unitLength / 2 + 1
        while i < (unitLength * 3 + 1) / 2 {
            let x = Double(i) / Double(unitLength)
            let v = Float((0.125 + 0.5 * (x - 1) * (x - 2)) / Double(unitLength))
            kernel[mid - i] = v
            kernel[mid + i] = v
            i += 1
        }
        return kernel
    }

    static func upscaleLine(_ cache: [Float], _ pixels: UnsafeMutableBufferPointer<Float>, _ kernel: [Float],
                            reduceBy: Int, pixel0: Int, unscaled0: Int, writeFrom: Int, writeTo: Int, pointInc: Int) {
        var p = pixel0 + pointInc * writeFrom
        for xout in writeFrom..<writeTo {
            let xin = (xout - unscaled0 + reduceBy - 1) / reduceBy
            let x = reduceBy - 1 - (xout - unscaled0 + reduceBy - 1) % reduceBy
            pixels[p] = cache[xin - 2] * kernel[x]
                + cache[xin - 1] * kernel[x + reduceBy]
                + cache[xin] * kernel[x + 2 * reduceBy]
                + cache[xin + 1] * kernel[x + 3 * reduceBy]
            p += pointInc
        }
    }

    static func makeUpscaleKernel(_ unitLength: Int) -> [Float] {
        var kernel = [Float](repeating: 0, count: 4 * unitLength)
        let mid = 2 * unitLength
        kernel[0] = 0
        for i in 0..<unitLength {
            let x = Double(i) / Double(unitLength)
            let v = Float(2.0 / 3.0 - x * x * (1 - 0.5 * x))
            kernel[mid + i] = v
            kernel[mid - i] = v
        }
        for i in unitLength..<(2 * unitLength) {
            let x = Double(i) / Double(unitLength)
            let v = Float((2.0 - x) * (2.0 - x) * (2.0 - x) / 6.0)
            kernel[mid + i] = v
            kernel[mid - i] = v
        }
        return kernel
    }

    /// `convolveLine`: symmetric one-sided kernel, edge pixels replicated through the running tail sums.
    static func convolveLine(_ input: [Float], _ pixels: UnsafeMutableBufferPointer<Float>, _ kern: [Float],
                             _ kernSum: [Float], readFrom: Int, readTo: Int, writeFrom: Int, writeTo: Int,
                             point0: Int, pointInc: Int) {
        let length = input.count
        let first = input[0]
        let last = input[length - 1]
        let kern0 = kern[0]
        let kRadius = kern.count
        let firstPart = kRadius < length ? kRadius : length
        var p = point0 + writeFrom * pointInc
        var i = writeFrom
        while i < firstPart {
            var result = input[i] * kern0
            result += kernSum[i] * first
            if i + kRadius > length { result += kernSum[length - i - 1] * last }
            for k in stride(from: 1, to: kRadius, by: 1) {
                var v: Float = 0
                if i - k >= 0 { v += input[i - k] }
                if i + k < length { v += input[i + k] }
                result += kern[k] * v
            }
            pixels[p] = result
            i += 1; p += pointInc
        }
        let iEndInside = length - kRadius < writeTo ? length - kRadius : writeTo
        while i < iEndInside {
            var result = input[i] * kern0
            for k in stride(from: 1, to: kRadius, by: 1) {
                result += kern[k] * (input[i - k] + input[i + k])
            }
            pixels[p] = result
            i += 1; p += pointInc
        }
        while i < writeTo {
            var result = input[i] * kern0
            if i < kRadius { result += kernSum[i] * first }
            if i + kRadius >= length { result += kernSum[length - i - 1] * last }
            for k in stride(from: 1, to: kRadius, by: 1) {
                var v: Float = 0
                if i - k >= 0 { v += input[i - k] }
                if i + k < length { v += input[i + k] }
                result += kern[k] * v
            }
            pixels[p] = result
            i += 1; p += pointInc
        }
    }

    /// `makeGaussianKernel(sigma, accuracy, maxRadius)`: (kernel, running sum of the tail beyond each element).
    public static func makeGaussianKernel(sigma: Double, accuracy: Double, maxRadius: Int) -> (kernel: [Float], runningSum: [Float]) {
        // Java: (int)Math.ceil(…) + 1 with a saturating cast (NaN → 0); clamped here so huge σ cannot overflow.
        let maxRadius = maxRadius < 50 ? 50 : maxRadius
        var kRadius = min(javaInt((sigma * (-2 * FdLibm.log(accuracy)).squareRoot()).rounded(.up)), maxRadius) + 1
        if kRadius > maxRadius { kRadius = maxRadius }
        if kRadius < 1 { kRadius = 1 }              // σ < 0 or accuracy > 1: ImageJ throws; keep one element
        var k0 = [Float](repeating: 0, count: kRadius)
        var k1 = [Float](repeating: 0, count: kRadius)
        for i in 0..<kRadius {
            k0[i] = Float(FdLibm.exp(-0.5 * Double(i) * Double(i) / sigma / sigma))
        }
        if kRadius < maxRadius && kRadius > 3 {     // edge correction
            var sqrtSlope = Double.greatestFiniteMagnitude
            var r = kRadius
            while r > kRadius / 2 {
                r -= 1
                let a = Double(k0[r]).squareRoot() / Double(kRadius - r)
                if a < sqrtSlope { sqrtSlope = a } else { break }
            }
            var r1 = r + 2
            while r1 < kRadius {
                k0[r1] = Float(Double((kRadius - r1) * (kRadius - r1)) * sqrtSlope * sqrtSlope)
                r1 += 1
            }
        }
        var sum: Double
        if kRadius < maxRadius {
            sum = Double(k0[0])
            for i in stride(from: 1, to: kRadius, by: 1) { sum += Double(2 * k0[i]) }
        } else {
            sum = sigma * (2 * Double.pi).squareRoot()
        }
        var rsum = 0.5 + 0.5 * Double(k0[0]) / sum
        for i in 0..<kRadius {
            let v = Double(k0[i]) / sum
            k0[i] = Float(v)
            rsum -= v
            k1[i] = Float(rsum)
        }
        return (k0, k1)
    }

    /// Java's `(int)` cast of a double: truncation toward zero, saturating at the Int32 range, NaN → 0.
    static func javaInt(_ d: Double) -> Int {
        if d.isNaN { return 0 }
        if d >= 2_147_483_647 { return Int(Int32.max) }
        if d <= -2_147_483_648 { return Int(Int32.min) }
        return Int(d.rounded(.towardZero))
    }
}
