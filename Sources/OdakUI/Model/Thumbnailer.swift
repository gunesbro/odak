import Foundation
import CoreGraphics
import LIFKit
import LIFRender

/// A `LIFFile` handed to background tasks.
///
/// `@unchecked Sendable`: `LIFFile` is immutable after init (its mapped `Data` and parsed series are `let`s)
/// and plane reads only slice the mapping, so concurrent reads are safe.
struct FileRef: @unchecked Sendable {
    let file: LIFFile
}

/// A `CGImage` handed between tasks. `@unchecked Sendable`: `CGImage` is immutable.
struct SendableImage: @unchecked Sendable {
    let image: CGImage
}

/// Small sidebar thumbnails composited on the CPU from a sparse sample of the middle Z plane.
///
/// Deliberately not routed through `RenderService`: a 64 px thumbnail needs about 16 samples per output pixel
/// per channel (≈ 65 k reads), which is far cheaper than uploading full planes to the GPU, and keeping it off
/// the render actor means thumbnails never queue in front of interactive renders.
enum Thumbnailer {
    /// Default display settings, the same rule as `OpenDocument`'s (visible, LUT from the file, full range).
    static func defaultSettings(for series: LIFSeries) -> [ChannelSettings] {
        series.channels.map { ChannelSettings(lut: $0.defaultLUT, max: (1 << min(max($0.bitDepth, 1), 16)) - 1) }
    }

    /// Renders `series` at Z = depth / 2, T = 0 to at most `maxPixel` on its long side. Each output pixel takes
    /// the maximum of a 4 × 4 grid of samples in its block, so sparse bright structures stay visible. Checks
    /// for cancellation between channels. Returns nil for an unreadable series.
    static func render(_ ref: FileRef, series index: Int, settings: [ChannelSettings]?,
                       maxPixel: Int = 64) throws -> CGImage? {
        let file = ref.file
        guard file.series.indices.contains(index) else { return nil }
        let series = file.series[index]
        guard file.unreadable[series.id] == nil, series.width > 0, series.height > 0 else { return nil }
        let settings = (settings?.count == series.channels.count ? settings : nil) ?? defaultSettings(for: series)
        let longSide = max(series.width, series.height)
        let outScale = min(1, Double(maxPixel) / Double(longSide))
        let w = max(1, Int((Double(series.width) * outScale).rounded()))
        let h = max(1, Int((Double(series.height) * outScale).rounded()))
        var rgb = [Float](repeating: 0, count: w * h * 3)
        let z = series.depth / 2
        let grid = 4

        for (c, s) in settings.enumerated() where s.visible {
            try Task.checkCancellation()
            let plane = try file.plane(series: index, channel: c, z: z, t: 0)
            let lo = Float(s.min), span = Float(max(s.max - s.min, 1))
            let invGamma = 1 / max(s.gamma, 0.1)
            let color = s.color
            for oy in 0..<h {
                let y0 = oy * series.height / h, y1 = max(y0 + 1, (oy + 1) * series.height / h)
                for ox in 0..<w {
                    let x0 = ox * series.width / w, x1 = max(x0 + 1, (ox + 1) * series.width / w)
                    var peak = 0
                    for gy in 0..<grid {
                        let y = y0 + (y1 - y0) * gy / grid
                        for gx in 0..<grid {
                            let x = x0 + (x1 - x0) * gx / grid
                            peak = max(peak, plane.sample(x: x, y: y))
                        }
                    }
                    var v = min(max((Float(peak) - lo) / span, 0), 1)
                    if v > 0 { v = powf(v, invGamma) }
                    let o = (oy * w + ox) * 3
                    rgb[o] += v * color.x
                    rgb[o + 1] += v * color.y
                    rgb[o + 2] += v * color.z
                }
            }
        }
        return makeImage(rgb, width: w, height: h)
    }

    static func makeImage(_ rgb: [Float], width w: Int, height h: Int) -> CGImage? {
        var bytes = [UInt8](repeating: 255, count: w * h * 4)
        for i in 0..<(w * h) {
            bytes[i * 4] = UInt8(min(max(rgb[i * 3], 0), 1) * 255)
            bytes[i * 4 + 1] = UInt8(min(max(rgb[i * 3 + 1], 0), 1) * 255)
            bytes[i * 4 + 2] = UInt8(min(max(rgb[i * 3 + 2], 0), 1) * 255)
        }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                       space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

/// Raw sample values under the cursor, read off the main actor.
enum PixelSampler {
    /// Values of every channel at (x, y): the plane at `z`, or the maximum over Z for a projection.
    static func values(_ ref: FileRef, series: Int, z: Int, t: Int, maxProjection: Bool,
                       x: Int, y: Int) throws -> [Int] {
        let info = ref.file.series[series]
        return try info.channels.indices.map { c in
            if maxProjection {
                var peak = 0
                for zi in 0..<info.depth {
                    try Task.checkCancellation()
                    peak = max(peak, try ref.file.plane(series: series, channel: c, z: zi, t: t).sample(x: x, y: y))
                }
                return peak
            }
            return try ref.file.plane(series: series, channel: c, z: z, t: t).sample(x: x, y: y)
        }
    }
}
