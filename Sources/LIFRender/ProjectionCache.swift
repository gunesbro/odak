import Foundation
import Metal
import LIFKit

/// Layout MUST stay identical to `MaxProjectParams` in Shaders.metal (2 x UInt32, 8 bytes).
struct MaxProjectParams {
    var sliceCount: UInt32
    var hasPrevious: UInt32
}

/// Computes and caches per-channel maximum-intensity projections along Z, entirely on the GPU.
///
/// The projection is computed for a channel regardless of whether it is visible; visibility is
/// applied later by `CompositeRenderer.composite`. Results are `.r8Unorm` / `.r16Unorm` textures
/// (same format as the source samples) that stay on the GPU. Not a pure value type: the cache holds
/// textures until `invalidate(file:)` is called.
public final class ProjectionCache {
    private struct Key: Hashable {
        let url: URL
        let series: Int
        let channel: Int
        let t: Int
    }

    /// Slices bound to the kernel at once (the texture array length per chunk).
    static let chunkSize = 64

    private let renderer: CompositeRenderer
    private let lock = NSLock()
    private var entries: [Key: MTLTexture] = [:]
    /// Bumped by `invalidate(file:)`; a projection computed across an invalidation is not cached.
    private var generations: [URL: Int] = [:]
    /// Test hook: runs after a projection is computed and before it is inserted into the cache.
    var beforeInsertHook: (() -> Void)?

    public init(renderer: CompositeRenderer) {
        self.renderer = renderer
    }

    /// Max-intensity projection of one channel over all Z planes of `series` at frame `t`.
    /// Cached by `(file.url, series, channel, t)`; repeated calls return the same texture object.
    /// Peak GPU memory is one chunk (<= 64 slices) plus two result textures, independent of depth.
    public func maxProjection(file: LIFFile, series: Int, channel: Int, t: Int = 0) throws -> MTLTexture {
        HeavyWorkProbe.note("projection")
        let key = Key(url: file.url, series: series, channel: channel, t: t)
        lock.lock()
        let hit = entries[key]
        let generation = generations[file.url, default: 0]
        lock.unlock()
        if let hit { return hit }

        let texture = try project(file: file, series: series, channel: channel, t: t)
        beforeInsertHook?()

        lock.lock()
        defer { lock.unlock() }
        if let raced = entries[key] { return raced }   // another thread finished first
        // Invalidated while computing: return the (possibly stale) result but do not cache it.
        if generations[file.url, default: 0] == generation { entries[key] = texture }
        return texture
    }

    /// Drops every cached projection that belongs to `file` (matched by `file.url`) and
    /// prevents projections already in flight from being cached.
    public func invalidate(file: LIFFile) {
        lock.lock()
        defer { lock.unlock() }
        generations[file.url, default: 0] += 1
        entries = entries.filter { $0.key.url != file.url }
    }

    /// Drops the cached projections of one series of `file` (a batch export releases each series when it is
    /// done). Projections of `file` in flight are not cached either.
    public func invalidate(file: LIFFile, series: Int) {
        lock.lock()
        defer { lock.unlock() }
        generations[file.url, default: 0] += 1
        entries = entries.filter { $0.key.url != file.url || $0.key.series != series }
    }

    // MARK: - Projection

    private func project(file: LIFFile, series: Int, channel: Int, t: Int) throws -> MTLTexture {
        guard file.series.indices.contains(series) else { throw LIFError.outOfRange("series \(series)") }
        let depth = file.series[series].depth
        guard depth > 0 else { throw LIFError.outOfRange("series \(series) has no Z planes") }

        let pipeline = try renderer.maxProjectPipeline()
        let device = renderer.device

        // Fetch the first plane up front: it fixes the size/format and validates series/channel/t.
        let first = try file.plane(series: series, channel: channel, z: 0, t: t)
        guard first.width > 0, first.height > 0, first.bytesPerSample == 1 || first.bytesPerSample == 2 else {
            throw LIFRenderError.invalidPlane("unsupported plane \(first.width)x\(first.height), \(first.bytesPerSample) bytes/sample")
        }
        let format: MTLPixelFormat = first.bytesPerSample == 2 ? .r16Unorm : .r8Unorm

        func makeResult() throws -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: first.width,
                                                             height: first.height, mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite]
            d.resourceOptions = renderer.cpuStorage
            guard let tex = device.makeTexture(descriptor: d) else { throw LIFRenderError.textureFailed }
            return tex
        }

        // One chunk-sized staging array, reused for every chunk (safe: each chunk is awaited before refilling).
        let d = MTLTextureDescriptor()
        d.textureType = .type2DArray
        d.pixelFormat = format
        d.width = first.width
        d.height = first.height
        d.arrayLength = min(Self.chunkSize, depth)
        d.usage = .shaderRead
        d.resourceOptions = renderer.cpuStorage
        guard let slices = device.makeTexture(descriptor: d) else { throw LIFRenderError.textureFailed }

        // Ping-pong between two result textures: chunk k folds the running max (`previous`) with its slices.
        var result = try makeResult()
        var spare: MTLTexture?
        var hasPrevious = false

        var start = 0
        while start < depth {
            let count = min(Self.chunkSize, depth - start)

            for i in 0..<count {
                let plane = try (start + i == 0 ? first : file.plane(series: series, channel: channel, z: start + i, t: t))
                    .packed()  // zero-copy unless pixel-interleaved
                guard plane.width == first.width, plane.height == first.height,
                      plane.bytesPerSample == first.bytesPerSample else {
                    throw LIFRenderError.invalidPlane("plane z=\(start + i) differs in size or sample format from z=0")
                }
                plane.data.withUnsafeBytes { raw in
                    slices.replace(region: MTLRegionMake2D(0, 0, plane.width, plane.height), mipmapLevel: 0,
                                   slice: i, withBytes: raw.baseAddress!, bytesPerRow: plane.rowBytes,
                                   bytesPerImage: plane.rowBytes * plane.height)
                }
            }

            let output: MTLTexture
            let previous: MTLTexture
            if hasPrevious {
                output = try spare ?? makeResult()
                previous = result
                spare = result          // the finished previous result becomes the next spare
            } else {
                output = result
                previous = renderer.placeholder
            }

            var params = MaxProjectParams(sliceCount: UInt32(count), hasPrevious: hasPrevious ? 1 : 0)
            guard let commandBuffer = renderer.makeCommandBuffer(),
                  let encoder = commandBuffer.makeComputeCommandEncoder() else { throw LIFRenderError.encodeFailed }
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(slices, index: 0)
            encoder.setTexture(previous, index: 1)
            encoder.setTexture(output, index: 2)
            encoder.setBytes(&params, length: MemoryLayout<MaxProjectParams>.stride, index: 0)
            let w = pipeline.threadExecutionWidth
            let h = max(1, pipeline.maxTotalThreadsPerThreadgroup / w)
            encoder.dispatchThreadgroups(
                MTLSize(width: (first.width + w - 1) / w, height: (first.height + h - 1) / h, depth: 1),
                threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1))
            encoder.endEncoding()

            start += count
            if start >= depth, output.storageMode == .managed {
                guard let blit = commandBuffer.makeBlitCommandEncoder() else { throw LIFRenderError.encodeFailed }
                blit.synchronize(resource: output)   // lets the CPU (tests) read the managed texture
                blit.endEncoding()
            }
            try renderer.run(commandBuffer)          // commit + wait per chunk bounds peak memory

            result = output
            hasPrevious = true
        }
        return result
    }
}
