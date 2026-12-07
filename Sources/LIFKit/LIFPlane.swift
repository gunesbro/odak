import Foundation

/// One 2-D plane (a single channel at one Z/T position) of a memory-mapped LIF file.
public struct LIFPlane: Sendable {
    public let width: Int
    public let height: Int
    public let bytesPerSample: Int
    public let bitDepth: Int
    public let rowBytes: Int
    /// Bytes from one pixel's sample to the next in a row: `bytesPerSample` for planar data, larger for
    /// pixel-interleaved channels (RGB), where it is the X dimension's BytesInc.
    public let pixelStride: Int
    /// A zero-copy slice of the mapped file. NOTE: its `startIndex` is the plane's offset in the
    /// file (non-zero), so never index it with 0-based integers; use `sample(x:y:)` or
    /// `withUnsafeBytes` (whose buffer starts at the first plane byte).
    public let data: Data

    public init(width: Int, height: Int, bytesPerSample: Int, bitDepth: Int, rowBytes: Int,
                pixelStride: Int? = nil, data: Data) {
        self.width = width
        self.height = height
        self.bytesPerSample = bytesPerSample
        self.bitDepth = bitDepth
        self.rowBytes = rowBytes
        self.pixelStride = max(pixelStride ?? bytesPerSample, bytesPerSample)
        self.data = data
    }

    /// True when samples are adjacent within a row, so rows of `rowBytes` can be handed to the GPU or
    /// ImageIO as they are.
    public var isPacked: Bool { pixelStride == bytesPerSample }

    /// The plane with adjacent samples. A packed plane is returned unchanged (zero-copy); an interleaved one
    /// is copied once into tightly packed rows (`rowBytes == width * bytesPerSample`). CPU work: call off the
    /// main actor.
    public func packed() -> LIFPlane {
        if isPacked { return self }
        let bps = bytesPerSample, outRow = width * bps
        var out = Data(count: outRow * height)
        out.withUnsafeMutableBytes { dst in
            data.withUnsafeBytes { src in
                for y in 0..<height {
                    for x in 0..<width {
                        let s = y * rowBytes + x * pixelStride, d = y * outRow + x * bps
                        guard s + bps <= src.count else { continue }
                        for i in 0..<bps { dst[d + i] = src[s + i] }
                    }
                }
            }
        }
        return LIFPlane(width: width, height: height, bytesPerSample: bps, bitDepth: bitDepth,
                        rowBytes: outRow, data: out)
    }

    /// Little-endian sample value; 0 when (x, y) is outside the plane.
    public func sample(x: Int, y: Int) -> Int {
        guard x >= 0, y >= 0, x < width, y < height else { return 0 }
        return data.withUnsafeBytes { Self.read($0, at: y * rowBytes + x * pixelStride, bytes: bytesPerSample) }
    }

    /// Calls `body` with each sample value, row by row.
    func forEachSample(_ body: (Int) -> Void) {
        data.withUnsafeBytes { raw in
            for y in 0..<height {
                let rowStart = y * rowBytes
                for x in 0..<width {
                    body(Self.read(raw, at: rowStart + x * pixelStride, bytes: bytesPerSample))
                }
            }
        }
    }

    private static func read(_ raw: UnsafeRawBufferPointer, at offset: Int, bytes: Int) -> Int {
        guard offset >= 0, offset + bytes <= raw.count else { return 0 }
        var v = 0
        for i in 0..<bytes { v |= Int(raw[offset + i]) << (8 * i) }
        return v
    }
}
