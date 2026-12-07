import Foundation
import Metal
import CoreGraphics
import LIFKit

public enum LIFRenderError: Error, Sendable {
    case noDevice
    case shaderLibraryUnavailable
    case pipelineFailed(String)
    case textureFailed
    /// A command buffer or compute encoder could not be created.
    case encodeFailed
    /// A plane's size or sample format is inconsistent (corrupt or unsupported file data).
    case invalidPlane(String)
    /// An image file could not be created or finalised.
    case exportFailed(String)
}

/// Per-channel uniforms passed to `composite_channels`.
/// Layout MUST stay identical to `ChannelUniform` in Shaders.metal:
///   offset  0: SIMD4<Float> colorMin  (xyz = colour, w = min in raw sample units)
///   offset 16: Float maxV, 20: Float invGamma, 24: Float sampleScale, 28: UInt32 visible
/// size/stride 32, alignment 16.
struct ChannelUniform {
    var colorMin: SIMD4<Float>
    var maxV: Float
    var invGamma: Float
    var sampleScale: Float
    var visible: UInt32
}

/// Layout MUST stay identical to `CompositeParams` in Shaders.metal (4 x UInt32, 16 bytes).
struct CompositeParams {
    var channelCount: UInt32
    var srcWidth: UInt32
    var srcHeight: UInt32
    /// Bit 0: clipping overlay (`CompositeRenderer.flagClippingOverlay`).
    var flags: UInt32 = 0
}

/// A composite: the image and, when the clipping overlay was on, what it painted.
public struct CompositeOutput {
    public let image: CGImage
    public let clipping: ClippingCounts?
}

/// Additively composites single-channel plane textures into an RGBA image on the GPU.
///
/// The command queue, compute pipeline and a placeholder texture are created once in `init`
/// and reused for every frame.
public final class CompositeRenderer {
    /// Maximum channels per composite (one shader pass). Extra channels are ignored.
    /// Must match `kMaxChannels` in Shaders.metal.
    public static let maxChannels = 8
    /// `CompositeParams.flags` bit of the clipping overlay (`kFlagClippingOverlay` in Shaders.metal).
    static let flagClippingOverlay: UInt32 = 1
    /// Clipping counters in the shader's `counters` buffer: below and at-or-above per channel slot, then the
    /// painted-blue and painted-red pixel counts.
    static let clipCounterCount = 2 * maxChannels + 2

    public let device: MTLDevice
    // Internal (not private) so `ProjectionCache` in this module can share the queue and storage mode.
    let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let library: MTLLibrary
    /// Test hook: when set, replaces `queue.makeCommandBuffer()` (return nil to simulate failure).
    var commandBufferProvider: (() -> MTLCommandBuffer?)?
    private let maxProjectLock = NSLock()
    private var maxProjectPipelineCache: MTLComputePipelineState?
    /// Bound to unused slots of the shader's texture array.
    let placeholder: MTLTexture
    /// Bound as the shader's counters buffer while the clipping overlay is off (never written then).
    private let placeholderCounters: MTLBuffer
    /// `.shared` on unified-memory GPUs, `.managed` otherwise (shared textures are not
    /// available on discrete macOS GPUs).
    let cpuStorage: MTLResourceOptions

    public init(device: MTLDevice = MTLCreateSystemDefaultDevice()!) throws {
        self.device = device
        guard let queue = device.makeCommandQueue() else { throw LIFRenderError.noDevice }
        self.queue = queue
        self.cpuStorage = device.hasUnifiedMemory ? .storageModeShared : .storageModeManaged

        let library = try Self.makeLibrary(device: device)
        self.library = library
        guard let function = library.makeFunction(name: "composite_channels") else {
            throw LIFRenderError.pipelineFailed("composite_channels not found in shader library")
        }
        do {
            pipeline = try device.makeComputePipelineState(function: function)
        } catch {
            throw LIFRenderError.pipelineFailed(String(describing: error))
        }

        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: 1, height: 1, mipmapped: false)
        desc.usage = .shaderRead
        desc.resourceOptions = cpuStorage
        guard let placeholder = device.makeTexture(descriptor: desc) else { throw LIFRenderError.textureFailed }
        var zero: UInt8 = 0
        placeholder.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &zero, bytesPerRow: 1)
        self.placeholder = placeholder
        let zeros = [UInt32](repeating: 0, count: Self.clipCounterCount)
        guard let counters = zeros.withUnsafeBytes({ raw in
            device.makeBuffer(bytes: raw.baseAddress!, length: raw.count, options: .storageModeShared)
        }) else { throw LIFRenderError.textureFailed }
        self.placeholderCounters = counters
    }

    /// Loads the compiled default library from the module bundle. When the package is built by
    /// the SwiftPM command line (which copies `.metal` resources without compiling them), falls
    /// back to compiling the bundled `Shaders.metal` source at runtime (once per renderer).
    private static func makeLibrary(device: MTLDevice) throws -> MTLLibrary {
        if let library = try? device.makeDefaultLibrary(bundle: ResourceBundle.module) {
            return library
        }
        guard let url = ResourceBundle.module.url(forResource: "Shaders", withExtension: "metal"),
              let source = try? String(contentsOf: url, encoding: .utf8) else {
            throw LIFRenderError.shaderLibraryUnavailable
        }
        do {
            return try device.makeLibrary(source: source, options: nil)
        } catch {
            throw LIFRenderError.pipelineFailed("Shaders.metal failed to compile: \(error)")
        }
    }

    func makeCommandBuffer() -> MTLCommandBuffer? {
        if let provider = commandBufferProvider { return provider() }
        return queue.makeCommandBuffer()
    }

    /// Commits, waits, and converts any GPU failure into a thrown error.
    func run(_ commandBuffer: MTLCommandBuffer) throws {
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        if let error = commandBuffer.error {
            throw LIFRenderError.pipelineFailed(String(describing: error))
        }
        guard commandBuffer.status == .completed else {
            throw LIFRenderError.pipelineFailed("command buffer ended with status \(commandBuffer.status.rawValue)")
        }
    }

    /// The `maxProject` compute pipeline, built on first use and then cached.
    func maxProjectPipeline() throws -> MTLComputePipelineState {
        maxProjectLock.lock()
        defer { maxProjectLock.unlock() }
        if let cached = maxProjectPipelineCache { return cached }
        guard let function = library.makeFunction(name: "maxProject") else {
            throw LIFRenderError.pipelineFailed("maxProject not found in shader library")
        }
        do {
            let state = try device.makeComputePipelineState(function: function)
            maxProjectPipelineCache = state
            return state
        } catch {
            throw LIFRenderError.pipelineFailed(String(describing: error))
        }
    }

    // MARK: - Upload

    /// Uploads a plane as an `.r8Unorm` (8-bit samples) or `.r16Unorm` (16-bit samples) texture.
    /// Raw sample values are uploaded unchanged; the shader rescales them to sample units.
    /// Throws `LIFRenderError.invalidPlane` for an empty, unsupported or too-short plane.
    /// Interleaved (RGB) planes are first copied into packed rows; packed planes upload zero-copy.
    public func upload(_ plane: LIFPlane) throws -> MTLTexture {
        HeavyWorkProbe.note("upload")
        let plane = plane.packed()
        guard plane.width > 0, plane.height > 0 else { throw LIFRenderError.invalidPlane("plane has no pixels") }
        guard plane.bytesPerSample == 1 || plane.bytesPerSample == 2 else {
            throw LIFRenderError.invalidPlane("unsupported bytesPerSample \(plane.bytesPerSample)")
        }
        guard plane.rowBytes >= plane.width * plane.bytesPerSample else {
            throw LIFRenderError.invalidPlane("rowBytes shorter than a row")
        }
        guard plane.data.count >= (plane.height - 1) * plane.rowBytes + plane.width * plane.bytesPerSample else {
            throw LIFRenderError.invalidPlane("plane data shorter than its dimensions")
        }

        let format: MTLPixelFormat = plane.bytesPerSample == 2 ? .r16Unorm : .r8Unorm
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: plane.width,
                                                            height: plane.height, mipmapped: false)
        desc.usage = .shaderRead
        desc.resourceOptions = cpuStorage
        guard let texture = device.makeTexture(descriptor: desc) else {
            throw LIFRenderError.textureFailed
        }
        // `withUnsafeBytes` starts at the slice's first byte (the plane's start), no copy.
        plane.data.withUnsafeBytes { raw in
            texture.replace(region: MTLRegionMake2D(0, 0, plane.width, plane.height), mipmapLevel: 0,
                            withBytes: raw.baseAddress!, bytesPerRow: plane.rowBytes)
        }
        return texture
    }

    // MARK: - Composite

    /// Composites `textures` (one per channel, matching `settings`) into an `.rgba8Unorm` `target`.
    /// RGB values are written as plain bytes interpreted as sRGB (no colour management).
    /// If `target` is larger than the sources it is filled by nearest-neighbour upscaling.
    /// At most `maxChannels` channels are used. `bitDepth` is the acquisition bit depth; `min`/`max`
    /// in `settings` are already in raw sample units, so it only serves as a sanity check.
    /// Blocks until the GPU has finished. With `options.clippingOverlay` the overlay is painted and its counts
    /// are returned (nil otherwise).
    /// Throws `LIFRenderError` if the GPU work cannot be encoded or fails.
    @discardableResult
    public func composite(textures: [MTLTexture], settings: [ChannelSettings], bitDepth: Int,
                          into target: MTLTexture, options: RenderOptions = RenderOptions()) throws -> ClippingCounts? {
        HeavyWorkProbe.note("render")
        let encoded = try encode(textures: textures, settings: settings, bitDepth: bitDepth, into: target,
                                 options: options)
        try run(encoded.commandBuffer)
        return encoded.counters.map { readCounts($0, slots: min(textures.count, Self.maxChannels),
                                                 pixels: target.width * target.height) }
    }

    /// Renders the composite into a new `CGImage` of `width*scale` x `height*scale` pixels (sRGB, RGBX).
    /// `scale` is 1 or 2 (nearest-neighbour upscale). Throws `LIFRenderError` on GPU/encode failure.
    public func render(textures: [MTLTexture], settings: [ChannelSettings], bitDepth: Int,
                       width: Int, height: Int, scale: Int = 1, options: RenderOptions = RenderOptions()) throws -> CGImage {
        try renderComposite(textures: textures, settings: settings, bitDepth: bitDepth, width: width, height: height,
                            scale: scale, options: options).image
    }

    /// `render`, also returning the clipping overlay's counts when `options.clippingOverlay` is set.
    public func renderComposite(textures: [MTLTexture], settings: [ChannelSettings], bitDepth: Int,
                                width: Int, height: Int, scale: Int = 1,
                                options: RenderOptions = RenderOptions()) throws -> CompositeOutput {
        HeavyWorkProbe.note("render")
        precondition(scale == 1 || scale == 2, "scale must be 1 or 2")
        precondition(width > 0 && height > 0, "render size must be positive")
        let outW = width * scale, outH = height * scale

        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: outW, height: outH,
                                                            mipmapped: false)
        desc.usage = [.shaderWrite, .shaderRead]
        desc.resourceOptions = cpuStorage
        guard let target = device.makeTexture(descriptor: desc) else {
            throw LIFRenderError.textureFailed
        }

        let encoded = try encode(textures: textures, settings: settings, bitDepth: bitDepth, into: target,
                                 options: options)
        let commandBuffer = encoded.commandBuffer
        if target.storageMode == .managed {
            guard let blit = commandBuffer.makeBlitCommandEncoder() else { throw LIFRenderError.encodeFailed }
            blit.synchronize(resource: target)
            blit.endEncoding()
        }
        try run(commandBuffer)

        let bytesPerRow = outW * 4
        var bytes = Data(count: bytesPerRow * outH)
        bytes.withUnsafeMutableBytes { raw in
            target.getBytes(raw.baseAddress!, bytesPerRow: bytesPerRow,
                            from: MTLRegionMake2D(0, 0, outW, outH), mipmapLevel: 0)
        }
        let provider = CGDataProvider(data: bytes as CFData)!
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
        let image = CGImage(width: outW, height: outH, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
                            space: colorSpace, bitmapInfo: bitmapInfo, provider: provider, decode: nil,
                            shouldInterpolate: false, intent: .defaultIntent)!
        let clipping = encoded.counters.map { readCounts($0, slots: min(textures.count, Self.maxChannels),
                                                         pixels: outW * outH) }
        return CompositeOutput(image: image, clipping: clipping)
    }

    /// The clipping counters after the GPU finished (shared buffer, read directly).
    private func readCounts(_ buffer: MTLBuffer, slots: Int, pixels: Int) -> ClippingCounts {
        let n = Self.maxChannels
        let raw = buffer.contents().bindMemory(to: UInt32.self, capacity: Self.clipCounterCount)
        return ClippingCounts(below: (0..<slots).map { Int(raw[$0]) },
                              atOrAbove: (0..<slots).map { Int(raw[n + $0]) },
                              paintedBelow: Int(raw[2 * n]), paintedAtOrAbove: Int(raw[2 * n + 1]), pixels: pixels)
    }

    /// Encodes the compositing pass; returns the (uncommitted) command buffer and, with the clipping overlay on,
    /// the zeroed counters buffer the pass fills.
    /// Throws `encodeFailed` if Metal cannot create a command buffer or encoder.
    private func encode(textures: [MTLTexture], settings: [ChannelSettings], bitDepth: Int,
                        into target: MTLTexture,
                        options: RenderOptions) throws -> (commandBuffer: MTLCommandBuffer, counters: MTLBuffer?) {
        precondition(textures.count == settings.count, "one ChannelSettings per texture is required")
        precondition(target.pixelFormat == .rgba8Unorm, "target must be .rgba8Unorm")
        assert((1...16).contains(bitDepth), "unsupported bitDepth \(bitDepth)")
        // The kernel indexes every source with the first texture's dimensions; differing sizes would read
        // out of bounds. Pixel formats may differ (the shader scales each texture by its own format).
        if let first = textures.first {
            precondition(textures.allSatisfy { $0.width == first.width && $0.height == first.height },
                         "all source textures must share the first texture's width and height")
        }

        let count = min(textures.count, Self.maxChannels)
        let srcW = textures.first?.width ?? 1
        let srcH = textures.first?.height ?? 1

        var uniforms = [ChannelUniform]()
        uniforms.reserveCapacity(Self.maxChannels)
        for i in 0..<count {
            let s = settings[i]
            let minV = Float(s.min)
            let maxV = s.max > s.min ? Float(s.max) : Float(s.min + 1)
            let gamma: Float = (s.gamma.isFinite && s.gamma > 0) ? s.gamma : 1
            let sampleScale: Float = textures[i].pixelFormat == .r16Unorm ? 65535 : 255
            let c = s.color
            uniforms.append(ChannelUniform(colorMin: SIMD4(c.x, c.y, c.z, minV), maxV: maxV, invGamma: 1 / gamma,
                                           sampleScale: sampleScale, visible: s.visible ? 1 : 0))
        }
        // Keep the buffer non-empty and fully sized so the shader never reads past it.
        while uniforms.count < Self.maxChannels {
            uniforms.append(ChannelUniform(colorMin: .zero, maxV: 1, invGamma: 1, sampleScale: 255, visible: 0))
        }
        var params = CompositeParams(channelCount: UInt32(count), srcWidth: UInt32(srcW), srcHeight: UInt32(srcH),
                                     flags: options.clippingOverlay ? Self.flagClippingOverlay : 0)
        // A fresh, zeroed counters buffer per pass (72 bytes; passes may overlap on other threads).
        var counters: MTLBuffer?
        if options.clippingOverlay {
            let zeros = [UInt32](repeating: 0, count: Self.clipCounterCount)
            counters = zeros.withUnsafeBytes { raw in
                device.makeBuffer(bytes: raw.baseAddress!, length: raw.count, options: .storageModeShared)
            }
            if counters == nil { throw LIFRenderError.encodeFailed }
        }

        guard let commandBuffer = makeCommandBuffer(),
              let encoder = commandBuffer.makeComputeCommandEncoder() else {
            throw LIFRenderError.encodeFailed
        }
        encoder.setComputePipelineState(pipeline)
        for i in 0..<Self.maxChannels {
            encoder.setTexture(i < count ? textures[i] : placeholder, index: i)
        }
        encoder.setTexture(target, index: Self.maxChannels)
        uniforms.withUnsafeBytes { raw in
            encoder.setBytes(raw.baseAddress!, length: raw.count, index: 0)
        }
        encoder.setBytes(&params, length: MemoryLayout<CompositeParams>.stride, index: 1)
        encoder.setBuffer(counters ?? placeholderCounters, offset: 0, index: 2)

        let w = pipeline.threadExecutionWidth
        let h = max(1, pipeline.maxTotalThreadsPerThreadgroup / w)
        let groupSize = MTLSize(width: w, height: h, depth: 1)
        let groups = MTLSize(width: (target.width + w - 1) / w, height: (target.height + h - 1) / h, depth: 1)
        encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: groupSize)
        encoder.endEncoding()
        return (commandBuffer, counters)
    }
}
