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

    public init(renderer: CompositeRenderer) {
        self.renderer = renderer
    }

    /// Max-intensity projection of one channel over all Z planes of `series` at frame `t`.
    /// Cached by `(file.url, series, channel, t)`; repeated calls return the same texture object.
    public func maxProjection(file: LIFFile, series: Int, channel: Int, t: Int = 0) throws -> MTLTexture {
        let key = Key(url: file.url, series: series, channel: channel, t: t)
        lock.lock()
        let hit = entries[key]
        lock.unlock()
        if let hit { return hit }

        let texture = try project(file: file, series: series, channel: channel, t: t)

        lock.lock()
        defer { lock.unlock() }
        if let raced = entries[key] { return raced }   // another thread finished first
        entries[key] = texture
        return texture
    }

    /// Drops every cached projection that belongs to `file` (matched by `file.url`).
    public func invalidate(file: LIFFile) {
        lock.lock()
        defer { lock.unlock() }
        entries = entries.filter { $0.key.url != file.url }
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
        precondition(first.bytesPerSample == 1 || first.bytesPerSample == 2,
                     "Unsupported bytesPerSample \(first.bytesPerSample)")
        let format: MTLPixelFormat = first.bytesPerSample == 2 ? .r16Unorm : .r8Unorm

        func makeResult() throws -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: first.width,
                                                             height: first.height, mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite]
            d.resourceOptions = renderer.cpuStorage
            guard let tex = device.makeTexture(descriptor: d) else { throw LIFRenderError.textureFailed }
            return tex
        }

        guard let commandBuffer = renderer.queue.makeCommandBuffer() else { throw LIFRenderError.noDevice }

        // Ping-pong between two result textures: chunk k folds the running max (`previous`) with its slices.
        var result = try makeResult()
        var spare: MTLTexture?
        var hasPrevious = false

        var start = 0
        while start < depth {
            let count = min(Self.chunkSize, depth - start)

            let d = MTLTextureDescriptor()
            d.textureType = .type2DArray
            d.pixelFormat = format
            d.width = first.width
            d.height = first.height
            d.arrayLength = count
            d.usage = .shaderRead
            d.resourceOptions = renderer.cpuStorage
            guard let slices = device.makeTexture(descriptor: d) else { throw LIFRenderError.textureFailed }

            for i in 0..<count {
                let plane = i == 0 && start == 0
                    ? first
                    : try file.plane(series: series, channel: channel, z: start + i, t: t)
                precondition(plane.width == first.width && plane.height == first.height
                             && plane.bytesPerSample == first.bytesPerSample,
                             "planes of one channel must share size and sample format")
                plane.data.withUnsafeBytes { raw in
                    slices.replace(region: MTLRegionMake2D(0, 0, plane.width, plane.height), mipmapLevel: 0,
                                   slice: i, withBytes: raw.baseAddress!, bytesPerRow: plane.rowBytes,
                                   bytesPerImage: plane.rowBytes * plane.height)
                }
            }

            let output: MTLTexture
            if hasPrevious {
                let next = try spare ?? makeResult()
                spare = result          // the finished previous result becomes the next spare
                output = next
            } else {
                output = result
            }
            let previous = hasPrevious ? (spare ?? renderer.placeholder) : renderer.placeholder

            var params = MaxProjectParams(sliceCount: UInt32(count), hasPrevious: hasPrevious ? 1 : 0)
            guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw LIFRenderError.noDevice }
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

            result = output
            hasPrevious = true
            start += count
        }

        if result.storageMode == .managed, let blit = commandBuffer.makeBlitCommandEncoder() {
            blit.synchronize(resource: result)   // lets the CPU (tests) read the managed texture
            blit.endEncoding()
        }
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        if let error = commandBuffer.error { throw LIFRenderError.pipelineFailed(String(describing: error)) }
        return result
    }
}
