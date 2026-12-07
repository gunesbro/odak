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
    /// Display-only options (the clipping overlay). Exports ignore them.
    var options = RenderOptions()
    /// The split view's tiles (nil: one composite). Exports ignore it (`ExportOptions.panel` describes a panel).
    var split: SplitRender? = nil

    var info: LIFSeries { file.series[series] }
}

/// What the split view renders: one image per tile, single-channel tiles grey with `grayscale`.
struct SplitRender: Sendable, Equatable {
    var tiles: [SplitTile]
    var grayscale: Bool
}

/// One rendered tile of the split view.
///
/// `@unchecked Sendable`: `CGImage` is immutable once created.
public struct TileImage: @unchecked Sendable {
    public let tile: SplitTile
    public let image: CGImage
    /// The clipping overlay's counts for this tile (nil when it was off).
    public let clipping: ClippingStats?

    public init(tile: SplitTile, image: CGImage, clipping: ClippingStats? = nil) {
        self.tile = tile
        self.image = image
        self.clipping = clipping
    }
}

/// The clipping overlay's counts as fractions of the image, per channel index of the series. Pure value data.
public struct ClippingStats: Equatable, Sendable {
    public struct Channel: Equatable, Sendable {
        /// Fraction (0…1) of pixels whose sample is below min.
        public var below: Double
        /// Fraction (0…1) of pixels whose sample is at or above max.
        public var atOrAbove: Double

        public init(below: Double, atOrAbove: Double) {
            self.below = below
            self.atOrAbove = atOrAbove
        }
    }

    /// Fraction of pixels the overlay paints blue (some visible channel below min, none at or above max).
    public var below: Double
    /// Fraction of pixels the overlay paints red (some visible channel at or above max).
    public var atOrAbove: Double
    /// Per visible channel (series channel index).
    public var channels: [Int: Channel]

    public init(below: Double, atOrAbove: Double, channels: [Int: Channel]) {
        self.below = below
        self.atOrAbove = atOrAbove
        self.channels = channels
    }

    /// Fractions from GPU counts; `channels[i]` is the series channel index of composited texture `i`.
    init(_ counts: ClippingCounts, channels: [Int]) {
        let total = Double(max(counts.pixels, 1))
        var perChannel: [Int: Channel] = [:]
        for (slot, c) in channels.enumerated() where slot < counts.below.count {
            perChannel[c] = Channel(below: Double(counts.below[slot]) / total,
                                    atOrAbove: Double(counts.atOrAbove[slot]) / total)
        }
        self.init(below: Double(counts.paintedBelow) / total, atOrAbove: Double(counts.paintedAtOrAbove) / total,
                  channels: perChannel)
    }

    /// The split view's numbers: each channel from its own tile, the painted fractions from the merge tile (or
    /// the largest of the single-channel tiles without one). Nil when no tile has counts.
    static func combined(_ tiles: [TileImage]) -> ClippingStats? {
        let counted = tiles.compactMap { tile in tile.clipping.map { (tile.tile, $0) } }
        guard !counted.isEmpty else { return nil }
        var channels: [Int: Channel] = [:]
        for (tile, stats) in counted {
            if let c = tile.channel, let own = stats.channels[c] { channels[c] = own }
        }
        if let merge = counted.first(where: { $0.0 == .merge })?.1 {
            for (c, value) in merge.channels where channels[c] == nil { channels[c] = value }
            return ClippingStats(below: merge.below, atOrAbove: merge.atOrAbove, channels: channels)
        }
        return ClippingStats(below: counted.map { $0.1.below }.max() ?? 0,
                             atOrAbove: counted.map { $0.1.atOrAbove }.max() ?? 0,
                             channels: channels)
    }
}

/// A rendered image handed back to the main actor.
///
/// `@unchecked Sendable`: `CGImage` is immutable once created.
struct RenderedImage: @unchecked Sendable {
    let image: CGImage
    /// The clipping overlay's counts (nil when it was off).
    var clipping: ClippingStats? = nil
    /// The split view's tiles (empty for a composite; `image` is then the last tile).
    var tiles: [TileImage] = []
}

/// A rendered view of a document, tagged with the document `revision` its request was taken at.
///
/// `@unchecked Sendable`: `CGImage` is immutable once created.
public struct RenderResult: @unchecked Sendable {
    public let image: CGImage
    public let revision: UInt64
    /// What the clipping overlay painted, when it was on (nil otherwise).
    public let clipping: ClippingStats?
    /// The split view's tiles in grid order (empty in composite mode, or when no channel is visible).
    public let tiles: [TileImage]

    public init(image: CGImage, revision: UInt64, clipping: ClippingStats? = nil, tiles: [TileImage] = []) {
        self.image = image
        self.revision = revision
        self.clipping = clipping
        self.tiles = tiles
    }
}

/// One composited export image, ready to be annotated and encoded outside the render actor.
///
/// `@unchecked Sendable`: `CGImage` is immutable once created; the rest is value data.
struct RenderedExport: @unchecked Sendable {
    let url: URL
    let image: CGImage
    let description: ExportDescription
    /// Pixel size for the scale bar (`pixelSizeMicrons / scale`), or nil for no scale bar.
    let scaleBarPixelSize: Double?
    /// A panel export: the tiles laid out by `PanelComposer` when writing (`image` is then the last tile).
    var panel: [PanelTile]? = nil
    var panelGutter = 2
    var panelLabels = true
}

/// File writing for exports: scale bar drawing, image encoding and IO. Runs in detached tasks, never in
/// the `RenderService` actor, so interactive renders are not queued behind an export.
enum ExportWriter {
    /// Draws the scale bars and writes the rendered images; checks for cancellation between files.
    static func write(_ items: [RenderedExport], options: ExportOptions) throws -> [URL] {
        for item in items {
            try Task.checkCancellation()
            var image = item.image
            if let tiles = item.panel {
                guard let montage = PanelComposer.compose(tiles, gutter: item.panelGutter, labels: item.panelLabels,
                                                          scaleBarPixelSize: item.scaleBarPixelSize) else {
                    throw LIFRenderError.exportFailed("could not lay out the panel")
                }
                image = montage
            } else if let pixelSize = item.scaleBarPixelSize {
                image = ScaleBar.draw(on: image, pixelSizeMicrons: pixelSize)
            }
            try ImageExporter.writeRendered(image, to: item.url, format: options.format,
                                            quality: options.jpegQuality, description: item.description,
                                            embedMetadata: options.embedMetadata)
        }
        return items.map(\.url)
    }

    /// `.tiffRaw`: the native planes of the visible channels at the current Z/T (one multi-page file for
    /// `.composite`, one file per channel for `.separate`). Projections are rejected.
    static func writeRaw(_ request: RenderRequest, to url: URL, options: ExportOptions) throws -> [URL] {
        guard request.projection == .none else {
            throw LIFError.outOfRange("raw export of a projection is not supported")
        }
        let info = request.info
        let visible = request.settings.indices.filter { request.settings[$0].visible }
        guard !visible.isEmpty else { throw LIFError.outOfRange("no visible channels to export") }
        let names = visible.map { RenderService.channelName(info.channels[$0]) }
        let planes = try visible.map { try request.file.plane(series: request.series, channel: $0,
                                                              z: request.z, t: request.t) }
        let description = ExportDescription(seriesName: info.name, objective: info.metadata.objective,
                                            pixelSizeMicrons: info.pixelSizeMicrons.x,
                                            zStepMicrons: info.zStepMicrons.map(abs), channelNames: names)
        let urls = ImageExporter.outputURLs(base: url, options: options, channelNames: names)
        if options.channels == .separate {
            for (i, target) in urls.enumerated() {
                try Task.checkCancellation()
                var single = description
                single.channelNames = [names[i]]
                try ImageExporter.writeRawTIFF(planes: [planes[i]], to: target, description: single,
                                               embedMetadata: options.embedMetadata)
            }
        } else {
            try Task.checkCancellation()
            try ImageExporter.writeRawTIFF(planes: planes, to: urls[0], description: description,
                                           embedMetadata: options.embedMetadata)
        }
        return urls
    }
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

    private(set) var budget: Int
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
        evictToBudget()
    }

    /// Changes the budget and evicts least-recently-used entries until the total fits.
    mutating func setBudget(_ newBudget: Int) {
        budget = max(0, newBudget)
        evictToBudget()
    }

    private mutating func evictToBudget() {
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

/// Owns all GPU work, off the main actor. Export encoding and file IO are not done here (see
/// `ExportWriter`): the actor only composites, so an export never queues interactive renders for long.
///
/// One shared `CompositeRenderer` (created on first use), one `ProjectionCache`, and two separate
/// memory pools, each capped at `textureBudgetBytes`: an LRU of uploaded plane textures, and the cached
/// max projections (when their summed size exceeds the cap, whole files' projections are dropped, least
/// recently used file first, because `ProjectionCache` can only invalidate per file).
/// Every render checks for task cancellation at entry and after each texture upload or projection.
public actor RenderService {
    public static let defaultTextureBudgetBytes = 512 * 1024 * 1024

    /// Cap of each memory pool (plane textures, projections). Change it with `setTextureBudget(_:)`.
    public private(set) var textureBudgetBytes: Int

    private var renderer: CompositeRenderer?
    private var projections: ProjectionCache?
    private var planeTextures: ByteCostLRU<TextureKey, MTLTexture>
    /// Byte cost of cached projections per file, and recency of each file's last projection use.
    private var projectionCosts: [URL: [TextureKey: Int]] = [:]
    private var projectionFiles: [URL: (file: SendableLIFFile, lastUse: UInt64)] = [:]
    private var projectionClock: UInt64 = 0
    /// Created on first use, only on GPUs whose textures need a synchronising blit (`renderPreview`).
    private var previewQueue: MTLCommandQueue?

    public init(textureBudgetBytes: Int = RenderService.defaultTextureBudgetBytes) {
        self.textureBudgetBytes = textureBudgetBytes
        self.planeTextures = ByteCostLRU(budget: textureBudgetBytes)
    }

    // MARK: - Diagnostics

    /// Keys of the plane textures currently cached.
    public func cachedTextureKeys() -> Set<TextureKey> { planeTextures.keys }

    /// The longer side of every output image composited since the last call (at most the last 256), and clears the
    /// record: tests check that previews never allocate full-resolution targets.
    public func drainTargetSides() -> [Int] {
        defer { targetSides.removeAll() }
        return targetSides
    }

    private var targetSides: [Int] = []

    private func noteTarget(width: Int, height: Int) {
        if targetSides.count < 256 { targetSides.append(max(width, height)) }
    }

    /// Summed `width * height * bytesPerSample` of the cached plane textures.
    public func cachedTextureBytes() -> Int { planeTextures.totalCost }

    // MARK: - Budget

    /// Sets the cap of both memory pools (Settings ▸ General ▸ GPU memory) and trims them at once: least
    /// recently used plane textures, then least recently used files' projections, until each pool fits.
    public func setTextureBudget(_ bytes: Int) {
        textureBudgetBytes = max(0, bytes)
        planeTextures.setBudget(textureBudgetBytes)
        trimProjections()
    }

    /// Summed byte size of the cached max projections.
    public func cachedProjectionBytes() -> Int {
        projectionCosts.values.reduce(0) { $0 + $1.values.reduce(0, +) }
    }

    // MARK: - Lifecycle

    /// Drops every cached texture and projection of `file` (call when its last document closes).
    func evict(_ ref: SendableLIFFile) {
        let url = ref.file.url
        planeTextures.removeAll { $0.fileURL == url }
        projections?.invalidate(file: ref.file)
        projectionCosts[url] = nil
        projectionFiles[url] = nil
    }

    /// Drops the cached plane textures and projections of one series of `file` (a batch export calls this after
    /// each series of a file no window shows, so a batch never fills the caches with planes nobody looks at).
    func release(_ ref: SendableLIFFile, series: Int) {
        let url = ref.file.url
        planeTextures.removeAll { $0.fileURL == url && $0.series == series }
        projections?.invalidate(file: ref.file, series: series)
        if var costs = projectionCosts[url] {
            for key in costs.keys where key.series == series { costs[key] = nil }
            projectionCosts[url] = costs
        }
        if projectionCosts[url]?.isEmpty ?? false {
            projectionCosts[url] = nil
            projectionFiles[url] = nil
        }
    }

    // MARK: - Rendering

    /// Composites the visible channels of the request (all planes of a max projection, or one Z plane).
    func render(_ request: RenderRequest, scale: Int) throws -> RenderedImage {
        try Task.checkCancellation()
        try validate(scale: scale)
        if let split = request.split, !split.tiles.isEmpty {
            let tiles = try renderTiles(request, tiles: split.tiles, grayscale: split.grayscale, scale: scale,
                                        options: request.options)
            guard let last = tiles.last else { throw LIFRenderError.textureFailed }
            return RenderedImage(image: last.image, clipping: ClippingStats.combined(tiles), tiles: tiles)
        }
        var visible = request.settings.indices.filter { request.settings[$0].visible }
        if visible.isEmpty { visible = [0] }   // nothing visible: render black (channel 0, visible = false)
        let output = try composite(request, channels: visible, settings: visible.map { request.settings[$0] },
                                   scale: scale, options: request.options)
        return RenderedImage(image: output.image,
                             clipping: output.clipping.map { ClippingStats($0, channels: visible) })
    }

    /// The split view's tiles, one compositing pass each, from the same plane textures: every channel's texture
    /// is fetched once (from the cache, or read and uploaded once) and shared by its tile and the merge tile.
    /// Single-channel tiles are white (grey) with `grayscale`; the merge keeps the channels' colours.
    func renderTiles(_ request: RenderRequest, tiles: [SplitTile], grayscale: Bool, scale: Int,
                     options: RenderOptions) throws -> [TileImage] {
        let renderer = try makeRenderer()
        let info = request.info
        let visible = request.settings.indices.filter { request.settings[$0].visible }
        let needed = Array(Set(tiles.flatMap { tile -> [Int] in
            switch tile {
            case .channel(let c): return [c]
            case .merge: return Array(visible.prefix(CompositeRenderer.maxChannels))
            }
        }.filter { request.settings.indices.contains($0) })).sorted()
        var textures: [Int: MTLTexture] = [:]
        for c in needed {
            textures[c] = try texture(request, channel: c)
            try Task.checkCancellation()
        }
        return try tiles.compactMap { tile -> TileImage? in
            let (channels, settings) = tileInputs(tile, request: request, visible: visible, grayscale: grayscale,
                                                  available: textures)
            guard !channels.isEmpty else { return nil }
            try Task.checkCancellation()
            let bitDepth = channels.map { info.channels[$0].bitDepth }.max() ?? 8
            noteTarget(width: info.width * scale, height: info.height * scale)
            let output = try renderer.renderComposite(textures: channels.compactMap { textures[$0] }, settings: settings,
                                                      bitDepth: min(max(bitDepth, 1), 16), width: info.width,
                                                      height: info.height, scale: scale, options: options)
            return TileImage(tile: tile, image: output.image,
                             clipping: output.clipping.map { ClippingStats($0, channels: channels) })
        }
    }

    /// Largest plane side the viewer shows in one piece (Metal's texture limit on Apple GPUs; no tiling yet).
    public static let maxPlaneSide = 16384

    /// Composites the visible channels like `render(_:scale:)`, but into a target whose longer side is at most
    /// `maxPixels` (nearest-neighbour sampling in the compositing kernel), so a small preview (MCP
    /// `get_snapshot` without a window) never allocates a full-resolution RGBA image.
    func renderPreview(_ request: RenderRequest, maxPixels: Int) throws -> RenderedImage {
        try Task.checkCancellation()
        let info = request.info
        let longest = max(info.width, info.height)
        guard maxPixels > 0, longest > maxPixels else { return try render(request, scale: 1) }
        let factor = Double(maxPixels) / Double(longest)
        let outW = max(1, Int((Double(info.width) * factor).rounded()))
        let outH = max(1, Int((Double(info.height) * factor).rounded()))
        var visible = request.settings.indices.filter { request.settings[$0].visible }
        if visible.isEmpty { visible = [0] }
        let renderer = try makeRenderer()
        let textures = try visible.map { channel -> MTLTexture in
            let uploaded = try self.texture(request, channel: channel)
            try Task.checkCancellation()
            return uploaded
        }
        let bitDepth = visible.map { info.channels[$0].bitDepth }.max() ?? 8
        let output = try compositePreview(renderer, textures: textures, settings: visible.map { request.settings[$0] },
                                          bitDepth: bitDepth, width: outW, height: outH, options: request.options)
        return RenderedImage(image: output.image, clipping: output.counts.map { ClippingStats($0, channels: visible) })
    }

    /// The split view's tiles like `renderTiles`, but each into a target whose longer side is at most `maxTileSide`
    /// (nearest-neighbour sampling in the compositing kernel), so a small preview of a split view (MCP
    /// `get_snapshot` without a window) never allocates full-resolution images. Same cached textures.
    func renderTilesPreview(_ request: RenderRequest, tiles: [SplitTile], grayscale: Bool,
                            maxTileSide: Int) throws -> [TileImage] {
        try Task.checkCancellation()
        let info = request.info
        let longest = max(info.width, info.height)
        let side = max(1, min(maxTileSide, longest))
        let factor = Double(side) / Double(longest)
        let outW = max(1, Int((Double(info.width) * factor).rounded()))
        let outH = max(1, Int((Double(info.height) * factor).rounded()))
        let renderer = try makeRenderer()
        let visible = request.settings.indices.filter { request.settings[$0].visible }
        var textures: [Int: MTLTexture] = [:]
        for c in Set(tiles.compactMap(\.channel) + visible.prefix(CompositeRenderer.maxChannels)).sorted()
        where request.settings.indices.contains(c) {
            textures[c] = try texture(request, channel: c)
            try Task.checkCancellation()
        }
        return try tiles.compactMap { tile -> TileImage? in
            let (channels, settings) = tileInputs(tile, request: request, visible: visible, grayscale: grayscale,
                                                  available: textures)
            guard !channels.isEmpty else { return nil }
            try Task.checkCancellation()
            let bitDepth = channels.map { info.channels[$0].bitDepth }.max() ?? 8
            let output = try compositePreview(renderer, textures: channels.compactMap { textures[$0] },
                                              settings: settings, bitDepth: bitDepth, width: outW, height: outH,
                                              options: request.options)
            return TileImage(tile: tile, image: output.image,
                             clipping: output.counts.map { ClippingStats($0, channels: channels) })
        }
    }

    /// The channels and settings one split tile composites: its channel (white with `grayscale`), or the visible
    /// channels for the merge.
    private func tileInputs(_ tile: SplitTile, request: RenderRequest, visible: [Int], grayscale: Bool,
                            available: [Int: MTLTexture]) -> ([Int], [ChannelSettings]) {
        switch tile {
        case .channel(let c):
            guard available[c] != nil else { return ([], []) }
            var s = request.settings[c]
            s.visible = true
            if grayscale { s.customColor = SIMD3(1, 1, 1) }
            return ([c], [s])
        case .merge:
            let channels = visible.prefix(CompositeRenderer.maxChannels).filter { available[$0] != nil }
            return (channels, channels.map { request.settings[$0] })
        }
    }

    /// Composites into a new `width` × `height` target (nearest-neighbour) and reads it back as an sRGB image.
    private func compositePreview(_ renderer: CompositeRenderer, textures: [MTLTexture], settings: [ChannelSettings],
                                  bitDepth: Int, width outW: Int, height outH: Int,
                                  options: RenderOptions) throws -> (image: CGImage, counts: ClippingCounts?) {
        noteTarget(width: outW, height: outH)
        let device = renderer.device
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: outW, height: outH,
                                                            mipmapped: false)
        desc.usage = [.shaderWrite, .shaderRead]
        desc.resourceOptions = device.hasUnifiedMemory ? .storageModeShared : .storageModeManaged
        guard let target = device.makeTexture(descriptor: desc) else { throw LIFRenderError.textureFailed }
        let counts = try renderer.composite(textures: textures, settings: settings,
                                            bitDepth: min(max(bitDepth, 1), 16), into: target, options: options)
        if target.storageMode == .managed {
            // Discrete GPUs: copy the result back to the CPU side before reading it.
            if previewQueue == nil { previewQueue = device.makeCommandQueue() }
            guard let buffer = previewQueue?.makeCommandBuffer(), let blit = buffer.makeBlitCommandEncoder() else {
                throw LIFRenderError.encodeFailed
            }
            blit.synchronize(resource: target)
            blit.endEncoding()
            buffer.commit()
            buffer.waitUntilCompleted()
        }
        let bytesPerRow = outW * 4
        var bytes = Data(count: bytesPerRow * outH)
        bytes.withUnsafeMutableBytes { raw in
            target.getBytes(raw.baseAddress!, bytesPerRow: bytesPerRow, from: MTLRegionMake2D(0, 0, outW, outH),
                            mipmapLevel: 0)
        }
        guard let provider = CGDataProvider(data: bytes as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: outW, height: outH, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: bytesPerRow, space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { throw LIFRenderError.encodeFailed }
        return (image, counts)
    }

    /// Composites the image(s) of a rendered export (`.jpeg`, `.png`, `.tiff8`) on the GPU. Scale bars,
    /// encoding and writing happen afterwards in `ExportWriter.write`, outside the actor.
    func renderExport(_ request: RenderRequest, to url: URL, options: ExportOptions) throws -> [RenderedExport] {
        try Task.checkCancellation()
        precondition(options.format != .tiffRaw, "raw TIFF export does not render")
        try validate(scale: options.scale)
        let info = request.info
        let visible = request.settings.indices.filter { request.settings[$0].visible }
        guard !visible.isEmpty else { throw LIFError.outOfRange("no visible channels to export") }
        let names = visible.map { Self.channelName(info.channels[$0]) }
        let scaledPixel = info.pixelSizeMicrons.x / Double(options.scale)
        let zStep = info.zStepMicrons.map(abs)
        let urls = ImageExporter.outputURLs(base: url, options: options, channelNames: names)
        if options.channels == .panel {
            let style = options.panel
            let tiles = SplitGrid.tiles(visible: visible, merge: style.merge)
            let rendered = try renderTiles(request, tiles: tiles, grayscale: style.grayscale, scale: options.scale,
                                           options: RenderOptions())
            guard let last = rendered.last else { throw LIFError.outOfRange("no visible channels to export") }
            let panel = rendered.map { tile -> PanelTile in
                let swatches: [SIMD3<Float>] = tile.tile.channel.map { [request.settings[$0].color] }
                    ?? visible.map { request.settings[$0].color }
                return PanelTile(image: tile.image, label: style.label(tile.tile), swatches: swatches)
            }
            let description = ExportDescription(seriesName: info.name, objective: info.metadata.objective,
                                                pixelSizeMicrons: scaledPixel, zStepMicrons: zStep, channelNames: names)
            return [RenderedExport(url: urls[0], image: last.image, description: description,
                                   scaleBarPixelSize: options.scaleBar ? scaledPixel : nil, panel: panel,
                                   panelGutter: PanelComposer.gutter(scale: options.scale), panelLabels: style.labels)]
        }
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
        return try jobs.map { job -> RenderedExport in
            // Exports never show the clipping overlay.
            let image = try composite(request, channels: job.channels, settings: job.settings, scale: options.scale,
                                      options: RenderOptions()).image
            let description = ExportDescription(seriesName: info.name, objective: info.metadata.objective,
                                                pixelSizeMicrons: scaledPixel, zStepMicrons: zStep,
                                                channelNames: job.names)
            return RenderedExport(url: job.url, image: image, description: description,
                                  scaleBarPixelSize: options.scaleBar ? scaledPixel : nil)
        }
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
                           scale: Int, options: RenderOptions) throws -> CompositeOutput {
        let renderer = try makeRenderer()
        let info = request.info
        let textures = try channels.map { channel -> MTLTexture in
            let uploaded = try self.texture(request, channel: channel)
            try Task.checkCancellation()   // after each upload / projection
            return uploaded
        }
        let bitDepth = channels.map { info.channels[$0].bitDepth }.max() ?? 8
        try Task.checkCancellation()
        noteTarget(width: info.width * scale, height: info.height * scale)
        return try renderer.renderComposite(textures: textures, settings: settings,
                                            bitDepth: min(max(bitDepth, 1), 16), width: info.width,
                                            height: info.height, scale: scale, options: options)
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
        trimProjections()
    }

    /// Drops least-recently-used files' projections until the projections fit the budget.
    private func trimProjections() {
        while cachedProjectionBytes() > textureBudgetBytes,
              let victim = projectionFiles.min(by: { $0.value.lastUse < $1.value.lastUse }) {
            projections?.invalidate(file: victim.value.file.file)
            projectionCosts[victim.key] = nil
            projectionFiles[victim.key] = nil
        }
    }
}
