import Foundation
import CoreGraphics
import Metal
import LIFKit
import LIFRender

/// Carries a `LIFFile` across concurrency domains.
///
/// `@unchecked Sendable`: `LIFFile` is immutable after `init` (only `let` properties, backed by a
/// read-only memory map), so concurrent reads from several threads are safe.
struct SendableLIFFile: @unchecked Sendable {
    let file: LIFFile
}

/// A value snapshot of everything a render or export needs, taken on the main actor.
///
/// `@unchecked Sendable`: `file` is immutable (see `SendableLIFFile`); everything else is plain value
/// data (`ChannelSettings` is a struct of value fields that LIFRender does not mark `Sendable`).
struct RenderRequest: @unchecked Sendable {
    let file: LIFFile
    let series: Int
    let z: Int
    let t: Int
    let projection: ProjectionMode
    /// One entry per channel of the series.
    let settings: [ChannelSettings]

    var info: LIFSeries { file.series[series] }
}

/// A rendered image handed back to the main actor.
///
/// `@unchecked Sendable`: `CGImage` is immutable once created.
struct RenderedImage: @unchecked Sendable {
    let image: CGImage
}

/// Cache key of one uploaded plane texture.
public struct TextureKey: Hashable, Sendable, CustomStringConvertible {
    public let fileURL: URL
    public let series: Int
    public let channel: Int
    public let z: Int
    public let t: Int

    public init(fileURL: URL, series: Int, channel: Int, z: Int, t: Int) {
        self.fileURL = fileURL
        self.series = series
        self.channel = channel
        self.z = z
        self.t = t
    }

    public var description: String { "\(fileURL.lastPathComponent)[s\(series) c\(channel) z\(z) t\(t)]" }
}

/// Least-recently-used cache bounded by the summed byte cost of its values.
struct ByteCostLRU<Key: Hashable, Value> {
    private struct Entry {
        var value: Value
        var cost: Int
        var lastUse: UInt64
    }

    let budget: Int
    private var entries: [Key: Entry] = [:]
    private var clock: UInt64 = 0
    private(set) var totalCost = 0

    init(budget: Int) {
        self.budget = max(0, budget)
    }

    var keys: Set<Key> { Set(entries.keys) }
    var count: Int { entries.count }

    /// Returns the value and marks it most recently used.
    mutating func value(for key: Key) -> Value? {
        guard var entry = entries[key] else { return nil }
        clock += 1
        entry.lastUse = clock
        entries[key] = entry
        return entry.value
    }

    /// Inserts (or replaces) a value, then evicts least-recently-used entries until the total cost
    /// fits the budget. A value costing more than the whole budget is not kept.
    mutating func insert(_ value: Value, cost: Int, for key: Key) {
        remove(key)
        guard cost <= budget else { return }
        clock += 1
        entries[key] = Entry(value: value, cost: cost, lastUse: clock)
        totalCost += cost
        while totalCost > budget, let oldest = entries.min(by: { $0.value.lastUse < $1.value.lastUse })?.key {
            remove(oldest)
        }
    }

    mutating func remove(_ key: Key) {
        if let old = entries.removeValue(forKey: key) { totalCost -= old.cost }
    }

    mutating func removeAll(where shouldRemove: (Key) -> Bool) {
        for key in entries.keys where shouldRemove(key) { remove(key) }
    }
}

/// Owns all GPU and export work, off the main actor.
///
/// One shared `CompositeRenderer` (created on first use), one `ProjectionCache`, and a byte-bounded
/// LRU of uploaded plane textures. Max projections are bounded by the same budget: when their summed
/// size exceeds it, whole files' projections are dropped (least recently used file first).
public actor RenderService {
    public static let defaultTextureBudgetBytes = 512 * 1024 * 1024

    public let textureBudgetBytes: Int

    private var renderer: CompositeRenderer?
    private var projections: ProjectionCache?
    private var planeTextures: ByteCostLRU<TextureKey, MTLTexture>
    /// Byte cost of cached projections per file, and recency of each file's last projection use.
    private var projectionCosts: [URL: [TextureKey: Int]] = [:]
    private var projectionFiles: [URL: (file: SendableLIFFile, lastUse: UInt64)] = [:]
    private var projectionClock: UInt64 = 0

    public init(textureBudgetBytes: Int = RenderService.defaultTextureBudgetBytes) {
        self.textureBudgetBytes = textureBudgetBytes
        self.planeTextures = ByteCostLRU(budget: textureBudgetBytes)
    }

    // MARK: - Diagnostics

    /// Keys of the plane textures currently cached.
    public func cachedTextureKeys() -> Set<TextureKey> { planeTextures.keys }

    /// Summed `width * height * bytesPerSample` of the cached plane textures.
    public func cachedTextureBytes() -> Int { planeTextures.totalCost }

    // MARK: - Lifecycle

    /// Drops every cached texture and projection of `file` (call when its last document closes).
    func evict(_ ref: SendableLIFFile) {
        let url = ref.file.url
        planeTextures.removeAll { $0.fileURL == url }
        projections?.invalidate(file: ref.file)
        projectionCosts[url] = nil
        projectionFiles[url] = nil
    }

    // MARK: - Rendering

    /// Composites the visible channels of the request (all planes of a max projection, or one Z plane).
    func render(_ request: RenderRequest, scale: Int) throws -> RenderedImage {
        try validate(scale: scale)
        var visible = request.settings.indices.filter { request.settings[$0].visible }
        if visible.isEmpty { visible = [0] }   // nothing visible: render black (channel 0, visible = false)
        return RenderedImage(image: try composite(request, channels: visible,
                                                  settings: visible.map { request.settings[$0] }, scale: scale))
    }

    /// Writes the request's image(s) as described by `options`; returns the written files.
    func export(_ request: RenderRequest, to url: URL, options: ExportOptions) throws -> [URL] {
        let info = request.info
        let visible = request.settings.indices.filter { request.settings[$0].visible }
        guard !visible.isEmpty else { throw LIFError.outOfRange("no visible channels to export") }
        let names = visible.map { Self.channelName(info.channels[$0]) }
        let pixelSize = info.pixelSizeMicrons.x
        let zStep = info.zStepMicrons.map(abs)

        if options.format == .tiffRaw {
            guard request.projection == .none else {
                throw LIFError.outOfRange("raw export of a projection is not supported")
            }
            let planes = try visible.map { try request.file.plane(series: request.series, channel: $0,
                                                                  z: request.z, t: request.t) }
            let description = ExportDescription(seriesName: info.name, objective: info.metadata.objective,
                                                pixelSizeMicrons: pixelSize, zStepMicrons: zStep,
                                                channelNames: names)
            let urls = ImageExporter.outputURLs(base: url, options: options, channelNames: names)
            if options.channels == .separate {
                for (i, target) in urls.enumerated() {
                    var single = description
                    single.channelNames = [names[i]]
                    try ImageExporter.writeRawTIFF(planes: [planes[i]], to: target, description: single)
                }
            } else {
                try ImageExporter.writeRawTIFF(planes: planes, to: urls[0], description: description)
            }
            return urls
        }

        try validate(scale: options.scale)
        let scaledPixel = pixelSize / Double(options.scale)
        let urls = ImageExporter.outputURLs(base: url, options: options, channelNames: names)
        var jobs: [(url: URL, channels: [Int], settings: [ChannelSettings], names: [String])] = []
        if options.channels == .separate {
            for (i, c) in visible.enumerated() {
                var s = request.settings[c]
                if !options.tintSeparateChannels { s.customColor = SIMD3(1, 1, 1) }
                jobs.append((urls[i], [c], [s], [names[i]]))
            }
        } else {
            jobs.append((urls[0], visible, visible.map { request.settings[$0] }, names))
        }
        for job in jobs {
            var image = try composite(request, channels: job.channels, settings: job.settings, scale: options.scale)
            if options.scaleBar { image = ScaleBar.draw(on: image, pixelSizeMicrons: scaledPixel) }
            let description = ExportDescription(seriesName: info.name, objective: info.metadata.objective,
                                                pixelSizeMicrons: scaledPixel, zStepMicrons: zStep,
                                                channelNames: job.names)
            try ImageExporter.writeRendered(image, to: job.url, format: options.format,
                                            quality: options.jpegQuality, description: description)
        }
        return urls
    }

    static func channelName(_ channel: LIFChannel) -> String {
        let name = channel.lutName.trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? "C\(channel.index)" : name
    }

    // MARK: - Internals

    private func validate(scale: Int) throws {
        guard scale == 1 || scale == 2 else { throw LIFError.outOfRange("scale \(scale) (must be 1 or 2)") }
    }

    private func makeRenderer() throws -> CompositeRenderer {
        if let renderer { return renderer }
        guard let device = MTLCreateSystemDefaultDevice() else { throw LIFRenderError.noDevice }
        let made = try CompositeRenderer(device: device)
        renderer = made
        projections = ProjectionCache(renderer: made)
        return made
    }

    private func composite(_ request: RenderRequest, channels: [Int], settings: [ChannelSettings],
                           scale: Int) throws -> CGImage {
        let renderer = try makeRenderer()
        let info = request.info
        let textures = try channels.map { try texture(request, channel: $0) }
        let bitDepth = channels.map { info.channels[$0].bitDepth }.max() ?? 8
        return try renderer.render(textures: textures, settings: settings, bitDepth: min(max(bitDepth, 1), 16),
                                   width: info.width, height: info.height, scale: scale)
    }

    private func texture(_ request: RenderRequest, channel: Int) throws -> MTLTexture {
        let renderer = try makeRenderer()
        let url = request.file.url
        switch request.projection {
        case .max:
            guard let projections else { throw LIFRenderError.noDevice }
            let texture = try projections.maxProjection(file: request.file, series: request.series,
                                                        channel: channel, t: request.t)
            noteProjection(request, channel: channel, texture: texture)
            return texture
        case .none:
            let key = TextureKey(fileURL: url, series: request.series, channel: channel, z: request.z, t: request.t)
            if let hit = planeTextures.value(for: key) { return hit }
            let plane = try request.file.plane(series: request.series, channel: channel, z: request.z, t: request.t)
            let texture = try renderer.upload(plane)
            planeTextures.insert(texture, cost: plane.width * plane.height * plane.bytesPerSample, for: key)
            return texture
        }
    }

    /// Tracks projection sizes and drops least-recently-used files' projections beyond the budget.
    private func noteProjection(_ request: RenderRequest, channel: Int, texture: MTLTexture) {
        let url = request.file.url
        let key = TextureKey(fileURL: url, series: request.series, channel: channel, z: -1, t: request.t)
        let bytesPerSample = texture.pixelFormat == .r16Unorm ? 2 : 1
        projectionCosts[url, default: [:]][key] = texture.width * texture.height * bytesPerSample
        projectionClock += 1
        projectionFiles[url] = (SendableLIFFile(file: request.file), projectionClock)

        func total() -> Int { projectionCosts.values.reduce(0) { $0 + $1.values.reduce(0, +) } }
        while total() > textureBudgetBytes,
              let victim = projectionFiles.min(by: { $0.value.lastUse < $1.value.lastUse }) {
            projections?.invalidate(file: victim.value.file.file)
            projectionCosts[victim.key] = nil
            projectionFiles[victim.key] = nil
        }
    }
}
