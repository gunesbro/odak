/// ImageJ's `Process ▸ Filters ▸ Median…` (ImageJ 1.54f `ij/plugin/filter/RankFilters.java`, public domain).
///
/// Ported semantics:
/// - Kernel: `makeLineRadii(radius)` (RankFilters.java l. 860–880): r² = ⌊radius²⌋ + 1, kRadius = ⌊√(r²)⌋, and per
///   line dy the half-width ⌊√(r² − dy²)⌋. For radius 1: r² = 2 → a full 3 × 3 square (9 points), not a cross.
/// - Out-of-image pixels are the nearest edge pixel (`readLineToCache` pads x with the edge pixel,
///   `readLineToCacheOrPad` repeats the first/last row), i.e. replicate edges.
/// - The value is the true median of the kNPoints (odd) values (`getMedian`, l. 723).
/// - Integer images are written back as `(int)(v + 0.5)`; a median of integers is one of them, so on
///   `Image2D<Float>` holding raw 8/12/16-bit values the result is exactly ImageJ's.
public enum RankFilter {
    /// The line half-widths of ImageJ's circular kernel: element dy + kRadius is the half-width of line dy.
    public static func lineRadii(radius: Double) -> [Int] {
        var radius = radius
        if radius >= 1.5 && radius < 1.75 { radius = 1.75 } else if radius >= 2.5 && radius < 2.85 { radius = 2.85 }
        // Java: (int)(radius*radius) + 1. Radii are clamped to 1000 px (ImageJ would run out of memory long before).
        let r2 = GaussianBlur.javaInt(min(radius * radius, 1_000_000)) + 1
        let kRadius = Int((Double(r2) + 1e-10).squareRoot())
        var half = [Int](repeating: 0, count: 2 * kRadius + 1)
        half[kRadius] = kRadius
        if kRadius >= 1 {
            for y in 1...kRadius {
                let dx = Int((Double(r2 - y * y) + 1e-10).squareRoot())
                half[kRadius - y] = dx
                half[kRadius + y] = dx
            }
        }
        return half
    }

    /// Median filter with ImageJ's kernel for `radius` (the auto-QC macro uses radius 1). Returns nil when
    /// `isCancelled` reports true (checked once per row).
    public static func median(_ image: Image2D<Float>, radius: Double = 1,
                              isCancelled: () -> Bool = { false }) -> Image2D<Float>? {
        let w = image.width, h = image.height
        guard w > 0, h > 0 else { return image }
        let half = lineRadii(radius: radius)
        let kRadius = (half.count - 1) / 2
        if kRadius == 1 && half == [1, 1, 1] { return median3x3(image, isCancelled: isCancelled) }
        let nPoints = half.reduce(0) { $0 + 2 * $1 + 1 }
        var out = [Float](repeating: 0, count: w * h)
        var buffer = [Float](repeating: 0, count: nPoints)
        let src = image.pixels
        for y in 0..<h {
            if isCancelled() { return nil }
            for x in 0..<w {
                var n = 0
                for dy in -kRadius...kRadius {
                    let yy = min(max(y + dy, 0), h - 1)
                    let hw = half[dy + kRadius]
                    for dx in -hw...hw {
                        let xx = min(max(x + dx, 0), w - 1)
                        buffer[n] = src[yy * w + xx]
                        n += 1
                    }
                }
                buffer.sort()
                out[y * w + x] = buffer[nPoints / 2]
            }
        }
        return Image2D(width: w, height: h, pixels: out)
    }

    private static func median3x3(_ image: Image2D<Float>, isCancelled: () -> Bool) -> Image2D<Float>? {
        let w = image.width, h = image.height
        var out = [Float](repeating: 0, count: w * h)
        let ok: Bool = image.pixels.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                for y in 0..<h {
                    if isCancelled() { return false }
                    let r0 = max(y - 1, 0) * w, r1 = y * w, r2 = min(y + 1, h - 1) * w
                    for x in 0..<w {
                        let xl = max(x - 1, 0), xr = min(x + 1, w - 1)
                        dst[r1 + x] = median9(src[r0 + xl], src[r0 + x], src[r0 + xr],
                                              src[r1 + xl], src[r1 + x], src[r1 + xr],
                                              src[r2 + xl], src[r2 + x], src[r2 + xr])
                    }
                }
                return true
            }
        }
        return ok ? Image2D(width: w, height: h, pixels: out) : nil
    }

    /// Median of nine values (Paeth's exchange network; selects the 5th smallest, exact for any values).
    @inline(__always)
    static func median9(_ a0: Float, _ a1: Float, _ a2: Float, _ a3: Float, _ a4: Float,
                        _ a5: Float, _ a6: Float, _ a7: Float, _ a8: Float) -> Float {
        var p0 = a0, p1 = a1, p2 = a2, p3 = a3, p4 = a4, p5 = a5, p6 = a6, p7 = a7, p8 = a8
        @inline(__always) func s(_ a: inout Float, _ b: inout Float) { if a > b { let t = a; a = b; b = t } }
        s(&p1, &p2); s(&p4, &p5); s(&p7, &p8)
        s(&p0, &p1); s(&p3, &p4); s(&p6, &p7)
        s(&p1, &p2); s(&p4, &p5); s(&p7, &p8)
        s(&p0, &p3); s(&p5, &p8); s(&p4, &p7)
        s(&p3, &p6); s(&p1, &p4); s(&p2, &p5)
        s(&p4, &p7); s(&p4, &p2); s(&p6, &p4)
        s(&p4, &p2)
        return p4
    }
}
