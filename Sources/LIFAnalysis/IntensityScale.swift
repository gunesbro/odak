/// How segmentation sees a plane's samples. CellProfiler (the reference) loads every plane through Bio-Formats as
/// float32 `raw / scale` and keeps several intermediates in float32; on flat (saturated) regions that rounding
/// creates exact ties that change seeds and boundaries, so matching CellProfiler pixel for pixel needs its scale.
public enum IntensityScale: Sendable, Equatable {
    /// As CellProfiler loads the plane: `Float(raw) / Float(rawMaximum)`, with CellProfiler's float32
    /// intermediates rounded to Float. The path the app runs.
    case cellProfiler(rawMaximum: Double)
    /// The raw values in Double throughout, no rescaling: equal to CellProfiler only where no float32 ties occur.
    /// For algorithm tests and for samples CellProfiler's loading cannot be reproduced for (see `bioFormats`).
    case rawDouble

    /// CellProfiler's scale for samples of `bytesPerSample` bytes, as python-bioformats chooses it from the
    /// pixel type: 1 byte (uint8) → 255, 2 bytes (uint16, which includes 12-bit Leica data: the LIF reader sets
    /// no MaxSampleValue) → 65535. Anything else → `.rawDouble`: 32-bit integer samples (scale 2^32) and float
    /// samples (scale 1) reach Odak already rounded to Float, so CellProfiler's float32 loading cannot be
    /// reproduced from them; results then match CellProfiler except at float32 ties. Documented choice, tested.
    public static func bioFormats(bytesPerSample: Int) -> IntensityScale {
        switch bytesPerSample {
        case 1: return .cellProfiler(rawMaximum: 255)
        case 2: return .cellProfiler(rawMaximum: 65535)
        default: return .rawDouble
        }
    }

    /// The divisor of `.cellProfiler`, nil for `.rawDouble`.
    public var rawMaximum: Double? {
        if case let .cellProfiler(m) = self { return m }
        return nil
    }

    /// The plane as segmentation works on it: rescaled in float32, or the raw values.
    func load(_ plane: Image2D<Float>) -> SegImage {
        guard let m = rawMaximum else { return SegImage(plane) }
        let scale = Float(m)
        return SegImage(width: plane.width, height: plane.height, pixels: plane.pixels.map { Double($0 / scale) })
    }
}
