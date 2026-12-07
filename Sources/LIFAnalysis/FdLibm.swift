/// `exp` and `log` ported from fdlibm 5.3 (`e_exp.c`, `e_log.c`; Sun Microsystems, freely redistributable;
/// the algorithms of Java's `StrictMath`), so the Gaussian kernel is bit-identical on Linux (glibc) and macOS
/// (Apple libm), whose `exp`/`log` may differ in the last bit. Pure Swift, no FMA, fixed evaluation order.
///
/// Note: ImageJ's `makeGaussianKernel` calls `Math.exp`/`Math.log`, which HotSpot may implement with intrinsics
/// that differ from `StrictMath` by up to 1 ulp. The kernel value is then cast to float, which absorbs such a
/// difference except in rare rounding-boundary cases (the golden kernels, made with `Math.exp` on JDK 21 x86_64,
/// match). A residual risk for the Fiji equivalence gate if Fiji's JVM/architecture differs.
enum FdLibm {
    private static func high(_ x: Double) -> Int32 { Int32(truncatingIfNeeded: x.bitPattern >> 32) }
    private static func low(_ x: Double) -> UInt32 { UInt32(truncatingIfNeeded: x.bitPattern) }
    private static func words(_ hi: Int32, _ lo: UInt32) -> Double {
        Double(bitPattern: UInt64(UInt32(bitPattern: hi)) << 32 | UInt64(lo))
    }

    // e_exp.c
    private static let halF: [Double] = [0.5, -0.5]
    private static let huge = 1.0e+300
    private static let twom1000 = 9.33263618503218878990e-302
    private static let oThreshold = 7.09782712893383973096e+02
    private static let uThreshold = -7.45133219101941108420e+02
    private static let ln2HI: [Double] = [6.93147180369123816490e-01, -6.93147180369123816490e-01]
    private static let ln2LO: [Double] = [1.90821492927058770002e-10, -1.90821492927058770002e-10]
    private static let invln2 = 1.44269504088896338700e+00
    private static let P1 = 1.66666666666666019037e-01
    private static let P2 = -2.77777777770155933842e-03
    private static let P3 = 6.61375632143793436117e-05
    private static let P4 = -1.65339022054652515390e-06
    private static let P5 = 4.13813679705723846039e-08

    static func exp(_ xIn: Double) -> Double {
        var x = xIn
        var hi = 0.0, lo = 0.0
        var k: Int32 = 0
        var hx = UInt32(bitPattern: high(x))
        let xsb = Int((hx >> 31) & 1)
        hx &= 0x7fff_ffff
        if hx >= 0x4086_2E42 {                       // |x| >= 709.78...
            if hx >= 0x7ff0_0000 {
                if ((hx & 0xfffff) | low(x)) != 0 { return x + x }   // NaN
                return xsb == 0 ? x : 0.0                           // exp(+-inf) = {inf, 0}
            }
            if x > oThreshold { return huge * huge }
            if x < uThreshold { return twom1000 * twom1000 }
        }
        if hx > 0x3fd6_2e42 {                        // |x| > 0.5 ln2
            if hx < 0x3FF0_A2B2 {                    // and |x| < 1.5 ln2
                hi = x - ln2HI[xsb]; lo = ln2LO[xsb]; k = Int32(1 - xsb - xsb)
            } else {
                k = Int32(invln2 * x + halF[xsb])    // truncation toward zero, as C's (int)
                let t = Double(k)
                hi = x - t * ln2HI[0]
                lo = t * ln2LO[0]
            }
            x = hi - lo
        } else if hx < 0x3e30_0000 {                 // |x| < 2**-28
            if huge + x > 1.0 { return 1.0 + x }
        } else {
            k = 0
        }
        let t = x * x
        let c = x - t * (P1 + t * (P2 + t * (P3 + t * (P4 + t * P5))))
        if k == 0 { return 1.0 - ((x * c) / (c - 2.0) - x) }
        let y = 1.0 - ((lo - (x * c) / (2.0 - c)) - hi)
        if k >= -1021 {
            if k == 1024 { return y * 2.0 * 0x1p1023 }
            return y * words(0x3ff0_0000 &+ (k << 20), 0)
        }
        return y * words(0x3ff0_0000 &+ ((k + 1000) << 20), 0) * twom1000
    }

    // e_log.c
    private static let ln2_hi = 6.93147180369123816490e-01
    private static let ln2_lo = 1.90821492927058770002e-10
    private static let two54 = 1.80143985094819840000e+16
    private static let Lg1 = 6.666666666666735130e-01
    private static let Lg2 = 3.999999999940941908e-01
    private static let Lg3 = 2.857142874366239149e-01
    private static let Lg4 = 2.222219843214978396e-01
    private static let Lg5 = 1.818357216161805012e-01
    private static let Lg6 = 1.531383769920937332e-01
    private static let Lg7 = 1.479819860511658591e-01

    static func log(_ xIn: Double) -> Double {
        var x = xIn
        var hx = high(x)
        let lx = low(x)
        var k: Int32 = 0
        if hx < 0x0010_0000 {                        // x < 2**-1022
            if ((hx & 0x7fff_ffff) | Int32(bitPattern: lx)) == 0 { return -Double.infinity }
            if hx < 0 { return Double.nan }
            k -= 54; x *= two54
            hx = high(x)
        }
        if hx >= 0x7ff0_0000 { return x + x }
        k += (hx >> 20) - 1023
        hx &= 0x000f_ffff
        let i0 = (hx &+ 0x95f64) & 0x10_0000
        x = words(hx | (i0 ^ 0x3ff0_0000), low(x))  // normalize x or x/2
        k += (i0 >> 20)
        let f = x - 1.0
        if (0x000f_ffff & (2 &+ hx)) < 3 {          // -2**-20 <= f < 2**-20
            if f == 0 {
                if k == 0 { return 0 }
                let dk = Double(k)
                return dk * ln2_hi + dk * ln2_lo
            }
            let R = f * f * (0.5 - 0.33333333333333333 * f)
            if k == 0 { return f - R }
            let dk = Double(k)
            return dk * ln2_hi - ((R - dk * ln2_lo) - f)
        }
        let s = f / (2.0 + f)
        let dk = Double(k)
        let z = s * s
        var i = hx &- 0x6147a
        let w = z * z
        let j = 0x6b851 &- hx
        let t1 = w * (Lg2 + w * (Lg4 + w * Lg6))
        let t2 = z * (Lg1 + w * (Lg3 + w * (Lg5 + w * Lg7)))
        i |= j
        let R = t2 + t1
        if i > 0 {
            let hfsq = 0.5 * f * f
            if k == 0 { return f - (hfsq - s * (hfsq + R)) }
            return dk * ln2_hi - ((hfsq - (s * (hfsq + R) + dk * ln2_lo)) - f)
        }
        if k == 0 { return f - s * (f - R) }
        return dk * ln2_hi - ((s * (f - R) - dk * ln2_lo) - f)
    }
}
