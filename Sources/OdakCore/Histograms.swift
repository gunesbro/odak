import Foundation
import LIFKit

/// Histograms of what the viewer shows, shared by the channel cards (`OdakUI.HistogramStore`) and MCP
/// `get_histogram`. CPU work over mapped planes: call off the main actor.
public enum Histograms {
    /// 256-bin histogram of the per-pixel maximum over Z of one channel at frame `t`: the image a max
    /// projection shows. Reads one mapped plane at a time into a running maximum; checks for cancellation
    /// between planes. (Moved from `HistogramStore.maxProjectionHistogram`, Task 11.)
    public static func maxProjection(_ file: LIFFile, series: Int, channel: Int, t: Int = 0) throws -> [Int] {
        HeavyWorkProbe.note("histogram")
        let info = file.series[series]
        let count = info.width * info.height
        var maximum = [UInt16](repeating: 0, count: count)
        var bitDepth = info.channels[channel].bitDepth
        for z in 0..<max(info.depth, 1) {
            try Task.checkCancellation()
            let p = try file.plane(series: series, channel: channel, z: z, t: t)
            bitDepth = p.bitDepth
            p.data.withUnsafeBytes { raw in
                maximum.withUnsafeMutableBufferPointer { out in
                    for y in 0..<p.height {
                        let row = y * p.rowBytes
                        for x in 0..<p.width {
                            let o = row + x * p.pixelStride
                            guard o + p.bytesPerSample <= raw.count else { continue }
                            let v: UInt16 = p.bytesPerSample == 2
                                ? UInt16(raw[o]) | UInt16(raw[o + 1]) << 8
                                : UInt16(raw[o])
                            let i = y * p.width + x
                            if v > out[i] { out[i] = v }
                        }
                    }
                }
            }
        }
        let shift = max(bitDepth - 8, 0)
        var bins = [Int](repeating: 0, count: 256)
        for v in maximum { bins[min(Int(v) >> shift, 255)] += 1 }
        return bins
    }
}
