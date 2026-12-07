/// The ImageJ macro language's number → text conversion, used where the auto-QC macro builds a command
/// argument from a number: `run("Find Maxima...", "prominence=" + peakThresh + …)` and
/// `run("Gaussian Blur...", "sigma=" + scale + " scaled")`. The command then parses the text back, so the value
/// the command really uses is `MacroNumber.roundTrip(x)` — e.g. `281.00317…` becomes `281.0032`.
///
/// Ported from ImageJ 1.54f `ij/macro/Interpreter.java` `toString(double)` (non-integers: `IJ.d2s(x, 4, 9)`,
/// then trailing zeros and a trailing "." removed) and `ij/IJ.java` `d2s(double, int, int)` / `d2s(double, int)`
/// (`DecimalFormat` patterns "0.0000" etc. with HALF_EVEN rounding of the exact binary value; scientific
/// "0.0000E0" for very small or very large magnitudes).
public enum MacroNumber {
    /// The text the macro interpreter produces for `"" + x`.
    public static func string(_ x: Double) -> String {
        guard x.isFinite else { return x.isNaN ? "NaN" : (x > 0 ? "Infinity" : "-Infinity") }
        // `(int)x == x` (Java's saturating cast): integers print without decimals.
        if abs(x) < 2_147_483_648.0, x == x.rounded(.towardZero) {
            return String(Int(x))
        }
        var s = d2s(x, significantDigits: 4, maxDigits: 9)
        if s.contains("."), !s.contains("E") {
            while s.hasSuffix("0") { s.removeLast() }
        }
        if s.hasSuffix(".") { s.removeLast() }
        return s
    }

    /// The value a command receives after the macro formats `x` into its argument string.
    public static func roundTrip(_ x: Double) -> Double {
        Double(string(x)) ?? x
    }

    /// `IJ.d2s(x, significantDigits, maxDigits)`.
    static func d2s(_ x: Double, significantDigits: Int, maxDigits: Int) -> String {
        let magnitude = ceilLog10(abs(x), fuzz: maxDigits)
        let decimals = x == 0 ? 0 : maxDigits - magnitude
        if decimals < 0 || magnitude < significantDigits + 1 - maxDigits {
            return scientific(x, fractionDigits: significantDigits)
        }
        var d = decimals
        if d > significantDigits { d = max(significantDigits, d - maxDigits + significantDigits) }
        return fixed(x, decimals: min(d, 9))
    }

    /// `(int)Math.ceil(Math.log10(a) + 0.223 * 10^-fuzz)`, evaluated without `log10` so it is identical on
    /// every platform: the smallest m with a · 10^(0.223·10^-fuzz) ≤ 10^m. (Differs from Java's `Math.log10`
    /// only when `a` is within ~1e-16 relative of the fuzzed boundary.)
    static func ceilLog10(_ a: Double, fuzz: Int) -> Int {
        guard a > 0, a.isFinite else { return 0 }
        // 10^(0.223e-9) = 1 + 0.223e-9 · ln 10 (to well below double precision of the boundary test).
        let delta = 0.223 * power10(-fuzz) * 2.302585092994046
        let scaled = a * (1 + delta)
        var m = 0
        if scaled > 1 {
            while scaled > power10(m) { m += 1 }
        } else {
            while scaled <= power10(m - 1) { m -= 1 }
        }
        return m
    }

    static func power10(_ n: Int) -> Double {
        if n >= 0 {
            var p = 1.0
            for _ in 0..<n { p *= 10 }   // exact up to 1e22
            return p
        }
        return 1.0 / power10(-n)
    }

    /// `IJ.d2s(x, decimals)`: `new DecimalFormat("0.00…").format(x)` with `decimals` fraction digits, rounding the
    /// exact binary value HALF_EVEN (ImageJ sets HALF_UP for the 0-decimal pattern `df[0]`).
    static func fixed(_ x: Double, decimals: Int) -> String {
        let negative = x.sign == .minus
        guard let q = roundedScaled(abs(x), decimals: decimals, halfUp: decimals == 0) else {
            // Outside the exact range (|x| ≥ ~2^63 / 10^decimals): plain double arithmetic.
            return (negative ? "-" : "") + String(abs(x))
        }
        var digits = String(q)
        if decimals > 0 {
            while digits.count <= decimals { digits = "0" + digits }
            let cut = digits.index(digits.endIndex, offsetBy: -decimals)
            digits = String(digits[..<cut]) + "." + String(digits[cut...])
        }
        // DecimalFormat keeps the sign of negative values that round to zero ("-0.0000").
        return (negative ? "-" : "") + digits
    }

    /// `new DecimalFormat("0.0000E0")` (fractionDigits = 4): one integer digit, HALF_EVEN, exponent without "+".
    /// Approximation: rounds `x / 10^e` in double arithmetic, not the exact binary value (only reached for
    /// |x| < ~1e-5 or ≥ 1e9, outside the values Odak formats).
    static func scientific(_ x: Double, fractionDigits: Int) -> String {
        let negative = x.sign == .minus
        let a = abs(x)
        if a == 0 { return (negative ? "-" : "") + "0." + String(repeating: "0", count: fractionDigits) + "E0" }
        var e = ceilLog10(a, fuzz: 30) - 1
        if a < power10(e) { e -= 1 }
        if a >= power10(e + 1) { e += 1 }
        let scale = power10(fractionDigits)
        var m = (e >= 0 ? a / power10(e) : a * power10(-e)) * scale
        m = m.rounded(.toNearestOrEven)
        if m >= 10 * scale { m /= 10; e += 1 }
        var digits = String(Int(m))
        while digits.count <= fractionDigits { digits = "0" + digits }
        let cut = digits.index(digits.startIndex, offsetBy: 1)
        let mantissa = fractionDigits > 0 ? String(digits[..<cut]) + "." + String(digits[cut...]) : digits
        return (negative ? "-" : "") + mantissa + "E" + String(e)
    }

    /// round(a · 10^decimals) (ties to even, or up with `halfUp`) computed exactly from a's binary value;
    /// nil if it does not fit.
    static func roundedScaled(_ a: Double, decimals: Int, halfUp: Bool = false) -> UInt64? {
        guard a.isFinite, a >= 0, decimals >= 0, decimals <= 9 else { return nil }
        if a == 0 { return 0 }
        var pow10: UInt64 = 1
        for _ in 0..<decimals { pow10 *= 10 }
        let mant: UInt64
        let exp2: Int
        if a.isNormal {
            mant = a.significandBitPattern | (1 << 52)
            exp2 = Int(a.exponent) - 52
        } else {
            mant = a.significandBitPattern
            exp2 = -1074
        }
        let (hi, lo) = mant.multipliedFullWidth(by: pow10)   // N = hi·2^64 + lo (< 2^87)
        if exp2 >= 0 {
            guard hi == 0, exp2 < 64, lo.leadingZeroBitCount > exp2 else { return nil }
            return lo << UInt64(exp2)
        }
        let s = -exp2
        if s >= 128 { return 0 }                              // N < 2^87 < half = 2^(s-1)
        // q = N >> s, rem = N mod 2^s, compared with half = 2^(s-1).
        let q: (hi: UInt64, lo: UInt64)
        let rem: (hi: UInt64, lo: UInt64)
        if s >= 64 {
            q = (0, hi >> UInt64(s - 64))
            let mask = s - 64 == 0 ? 0 : (UInt64.max >> UInt64(128 - s))
            rem = (hi & mask, lo)
        } else {
            q = (hi >> UInt64(s), (lo >> UInt64(s)) | (s == 0 ? 0 : hi << UInt64(64 - s)))
            rem = (0, lo & ((1 << UInt64(s)) - 1))
        }
        guard q.hi == 0 else { return nil }
        let half: (hi: UInt64, lo: UInt64) = s - 1 >= 64 ? (1 << UInt64(s - 1 - 64), 0) : (0, 1 << UInt64(s - 1))
        var result = q.lo
        if rem.hi > half.hi || (rem.hi == half.hi && rem.lo > half.lo) {
            result += 1
        } else if rem.hi == half.hi && rem.lo == half.lo && (halfUp || result & 1 == 1) {
            result += 1
        }
        return result
    }
}
