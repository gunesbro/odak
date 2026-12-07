import LIFKit

/// Display settings for one channel of a composite.
///
/// `min` and `max` are in raw sample units of the channel (e.g. 0...4095 for 12-bit data stored in
/// 16-bit samples), not normalised values.
public struct ChannelSettings: Codable, Equatable, Sendable {
    public var visible = true
    public var lut: LUTPreset
    public var customColor: SIMD3<Float>? = nil
    public var min: Int = 0
    public var max: Int
    public var gamma: Float = 1.0

    /// The additive colour of this channel: `customColor` when set, otherwise the LUT preset's colour.
    public var color: SIMD3<Float> { customColor ?? lut.rgb }

    public init(lut: LUTPreset, max: Int, visible: Bool = true, customColor: SIMD3<Float>? = nil,
                min: Int = 0, gamma: Float = 1.0) {
        self.visible = visible
        self.lut = lut
        self.customColor = customColor
        self.min = min
        self.max = max
        self.gamma = gamma
    }
}

extension LUTPreset {
    /// Linear RGB colour (0...1 per component) of the preset.
    public var rgb: SIMD3<Float> {
        switch self {
        case .red: return SIMD3(1, 0, 0)
        case .green: return SIMD3(0, 1, 0)
        case .blue: return SIMD3(0, 0, 1)
        case .cyan: return SIMD3(0, 1, 1)
        case .magenta: return SIMD3(1, 0, 1)
        case .yellow: return SIMD3(1, 1, 0)
        case .grey: return SIMD3(1, 1, 1)
        }
    }
}

/// Options of one composite that are not per-channel display settings.
public struct RenderOptions: Equatable, Codable, Sendable {
    /// Paint pixels with a visible channel below its `min` blue and at or above its `max` red (the overlay replaces
    /// the composite colour; red wins when both apply). Display only: exports never set it.
    public var clippingOverlay = false

    public init(clippingOverlay: Bool = false) {
        self.clippingOverlay = clippingOverlay
    }
}

/// What the clipping overlay painted, counted on the GPU by the same comparisons that paint it. Counts are of
/// output pixels (a 2× render counts each source pixel four times; fractions are unaffected).
public struct ClippingCounts: Equatable, Sendable {
    /// Output pixels whose sample is below `min`, one entry per composited texture (0 for hidden channels).
    public var below: [Int]
    /// Output pixels whose sample is at or above `max`, one entry per composited texture (0 for hidden channels).
    public var atOrAbove: [Int]
    /// Pixels painted blue (some visible channel below min, none at or above max).
    public var paintedBelow: Int
    /// Pixels painted red (some visible channel at or above max).
    public var paintedAtOrAbove: Int
    /// All output pixels.
    public var pixels: Int

    public init(below: [Int], atOrAbove: [Int], paintedBelow: Int, paintedAtOrAbove: Int, pixels: Int) {
        self.below = below
        self.atOrAbove = atOrAbove
        self.paintedBelow = paintedBelow
        self.paintedAtOrAbove = paintedAtOrAbove
        self.pixels = pixels
    }
}
