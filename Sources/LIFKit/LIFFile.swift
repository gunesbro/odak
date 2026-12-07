import Foundation

/// A memory-mapped Leica .lif file. Opening parses only the header; pixel pages are never touched.
public final class LIFFile {
    public let url: URL
    public let series: [LIFSeries]
    /// Series that cannot be read (missing/short block, unsupported layout), keyed by series index.
    public let unreadable: [Int: LIFError]

    /// The mapped file; kept alive for the lifetime of the object so plane slices stay valid.
    private let data: Data
    private let blocks: [String: LIFMemoryBlock]

    public init(url: URL) throws {
        HeavyWorkProbe.note("open")
        self.url = url
        let mapped = try Data(contentsOf: url, options: .alwaysMapped)
        let container = try LIFContainer.parse(mapped)
        let all = try LIFXMLParser.series(from: container.headerXML)
        var bad: [Int: LIFError] = [:]
        for s in all {
            do { _ = try Self.validate(s, blocks: container.blocks) } catch let e as LIFError { bad[s.id] = e }
        }
        self.data = mapped
        self.blocks = container.blocks
        self.series = all
        self.unreadable = bad
    }

    // MARK: - Validation (arithmetic only)

    private static func mul(_ a: Int, _ b: Int) throws -> Int {
        let (r, o) = a.multipliedReportingOverflow(by: b)
        if o { throw LIFError.outOfRange("size overflow") }
        return r
    }

    private static func add(_ a: Int, _ b: Int) throws -> Int {
        let (r, o) = a.addingReportingOverflow(b)
        if o { throw LIFError.outOfRange("size overflow") }
        return r
    }

    /// Returns the plane length, or throws why the series is unreadable.
    private static func validate(_ s: LIFSeries, blocks: [String: LIFMemoryBlock]) throws -> Int {
        guard let block = blocks[s.memoryBlockName] else { throw LIFError.missingBlock(s.memoryBlockName) }
        guard s.width > 0, s.height > 0, !s.channels.isEmpty else { throw LIFError.outOfRange("empty series") }
        guard let dimX = s.dimensions.first(where: { $0.id == .x }),
              let dimY = s.dimensions.first(where: { $0.id == .y }) else { throw LIFError.outOfRange("missing X/Y") }
        let dimZ = s.dimensions.first(where: { $0.id == .z })
        let dimT = s.dimensions.first(where: { $0.id == .t })
        var maxChannelInc = 0
        for c in s.channels {
            guard c.bytesPerSample >= 1, c.bytesPerSample <= 8, c.bitDepth >= 1, c.bytesInc >= 0 else {
                throw LIFError.outOfRange("bad channel")
            }
            maxChannelInc = max(maxChannelInc, c.bytesInc)
        }
        let maxBps = s.channels.map(\.bytesPerSample).max() ?? 1
        // X BytesInc is the pixel stride: the sample size for planar data, larger for interleaved (RGB) data.
        guard dimX.bytesInc >= maxBps else { throw LIFError.outOfRange("X stride smaller than a sample") }
        guard dimY.bytesInc >= 0, (dimZ?.bytesInc ?? 0) >= 0, (dimT?.bytesInc ?? 0) >= 0 else {
            throw LIFError.outOfRange("negative stride")
        }
        let minRow = try add(try mul(s.width - 1, dimX.bytesInc), maxBps)
        guard dimY.bytesInc >= minRow || s.height == 1 else {
            throw LIFError.outOfRange("row stride too small")
        }
        let planeLen = try add(try mul(s.height - 1, dimY.bytesInc), minRow)
        var extent = try add(maxChannelInc, planeLen)
        extent = try add(extent, try mul(s.depth - 1, dimZ?.bytesInc ?? 0))
        extent = try add(extent, try mul(s.frames - 1, dimT?.bytesInc ?? 0))
        guard extent <= block.size else { throw LIFError.truncated(at: try add(block.offset, block.size)) }
        return planeLen
    }

    // MARK: - Plane access

    public func plane(series index: Int, channel: Int, z: Int, t: Int = 0) throws -> LIFPlane {
        HeavyWorkProbe.note("plane")
        guard series.indices.contains(index) else { throw LIFError.outOfRange("series \(index)") }
        let s = series[index]
        if let err = unreadable[s.id] { throw err }
        guard s.channels.indices.contains(channel) else { throw LIFError.outOfRange("channel \(channel)") }
        guard z >= 0, z < s.depth else { throw LIFError.outOfRange("z \(z)") }
        guard t >= 0, t < s.frames else { throw LIFError.outOfRange("t \(t)") }
        guard let block = blocks[s.memoryBlockName], let rowBytes = s.dimensions.first(where: { $0.id == .y })?.bytesInc,
              let stride = s.dimensions.first(where: { $0.id == .x })?.bytesInc
        else { throw LIFError.missingBlock(s.memoryBlockName) }
        let ch = s.channels[channel]
        let zInc = s.dimensions.first(where: { $0.id == .z })?.bytesInc ?? 0
        let tInc = s.dimensions.first(where: { $0.id == .t })?.bytesInc ?? 0
        var start = try Self.add(block.offset, ch.bytesInc)
        start = try Self.add(start, try Self.mul(z, zInc))
        start = try Self.add(start, try Self.mul(t, tInc))
        let rowLen = try Self.add(try Self.mul(s.width - 1, stride), ch.bytesPerSample)
        let len = try Self.add(try Self.mul(s.height - 1, rowBytes), rowLen)
        let end = try Self.add(start, len)
        let blockEnd = try Self.add(block.offset, block.size)
        guard end <= blockEnd, end <= data.count else {
            throw LIFError.truncated(at: blockEnd)
        }
        return LIFPlane(width: s.width, height: s.height, bytesPerSample: ch.bytesPerSample,
                        bitDepth: ch.bitDepth, rowBytes: rowBytes, pixelStride: stride, data: data[start..<end])
    }

    // MARK: - Statistics

    /// 256 bins; samples deeper than 8 bits are binned by `>> (bitDepth - 8)`.
    public func histogram(series: Int, channel: Int, z: Int, t: Int = 0) throws -> [Int] {
        let p = try plane(series: series, channel: channel, z: z, t: t)
        let shift = max(p.bitDepth - 8, 0)
        var bins = [Int](repeating: 0, count: 256)
        p.forEachSample { bins[min($0 >> shift, 255)] += 1 }
        return bins
    }

    /// Percentile stretch limits in sample units. For >8-bit data the max is the top edge of its bin.
    public func autoContrast(series: Int, channel: Int, z: Int,
                             lowPercentile: Double = 0.1, highPercentile: Double = 99.9) throws -> (min: Int, max: Int) {
        let bins = try histogram(series: series, channel: channel, z: z)
        return Self.autoContrastLimits(bins: bins, bitDepth: self.series[series].channels[channel].bitDepth,
                                       lowPercentile: lowPercentile, highPercentile: highPercentile)
    }

    /// Percentile stretch limits in sample units from a 256-bin histogram (any source: one plane or a
    /// max projection). For >8-bit data the max is the top edge of its bin.
    public static func autoContrastLimits(bins: [Int], bitDepth: Int, lowPercentile: Double = 0.1,
                                          highPercentile: Double = 99.9) -> (min: Int, max: Int) {
        let shift = max(bitDepth - 8, 0)
        let total = bins.reduce(0, +)
        guard total > 0 else { return (0, (1 << bitDepth) - 1) }
        let lowTarget = Double(total) * lowPercentile / 100
        let highTarget = Double(total) * highPercentile / 100
        var cum = 0
        var lo: Int?
        var hi = 255
        for (i, n) in bins.enumerated() {
            cum += n
            if lo == nil, Double(cum) > lowTarget { lo = i }
            if Double(cum) >= highTarget { hi = i; break }
        }
        let loBin = min(lo ?? 0, hi)
        return (loBin << shift, ((hi + 1) << shift) - 1)
    }
}
