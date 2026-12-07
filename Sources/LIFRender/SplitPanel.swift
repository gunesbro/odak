import Foundation
import CoreGraphics
import CoreText
import LIFKit

// The split-channel view's shared rules (tiles, grid, panel montage), used by the viewer (OdakUI), the render
// actor (OdakCore) and "Panel (as shown)" exports. Pure CoreGraphics/CoreText: safe on any thread.

/// One tile of the split view: a channel (series channel index) or the merge of the visible channels.
public enum SplitTile: Hashable, Sendable, Codable {
    case channel(Int)
    case merge

    public var channel: Int? {
        if case .channel(let c) = self { return c }
        return nil
    }
}

/// Which tiles the split view shows and how they are laid out.
public enum SplitGrid {
    /// The viewer's gutter between tiles, in points (SplitView board).
    public static let gutter: CGFloat = 2
    /// The viewer's grid colour behind the tiles, seen in the gutters (SplitView board: #3a3a3c).
    public static var gutterColor: CGColor { CGColor(srgbRed: 58 / 255, green: 58 / 255, blue: 60 / 255, alpha: 1) }

    /// The visible channels in channel order, then the merge tile when `merge` is on and more than one channel
    /// is visible (a merge of one channel would repeat it). No visible channel: no tile.
    public static func tiles(visible: [Int], merge: Bool) -> [SplitTile] {
        var tiles = visible.map(SplitTile.channel)
        if merge, visible.count > 1 { tiles.append(.merge) }
        return tiles
    }

    /// Columns and rows for `count` tiles: 1 → 1×1, 2 → 1×2, 3 → 1×3, 4 → 2×2, 5–6 → 2×3, 7–9 → 3×3, else
    /// ⌈√n⌉ columns and as many rows as needed (rows × columns).
    public static func dimensions(count n: Int) -> (columns: Int, rows: Int) {
        switch n {
        case ...0: return (0, 0)
        case 1: return (1, 1)
        case 2: return (2, 1)
        case 3: return (3, 1)
        case 4: return (2, 2)
        case 5, 6: return (3, 2)
        case 7...9: return (3, 3)
        default:
            var columns = Int(Double(n).squareRoot())
            if columns * columns < n { columns += 1 }
            return (columns, (n + columns - 1) / columns)
        }
    }

    /// The tile frames (row-major, origin top-left, y down) for `count` tiles in `size` with `gutter` between
    /// them. With `aspect` (image width / height) the tiles keep the image's shape and the grid is centred;
    /// without it they fill `size`. Tile sides are whole points; a size too small leaves zero-sized tiles.
    public static func frames(count: Int, in size: CGSize, gutter: CGFloat, aspect: CGFloat? = nil) -> [CGRect] {
        let (columns, rows) = dimensions(count: count)
        guard columns > 0, rows > 0 else { return [] }
        let availableW = max(0, size.width - CGFloat(columns - 1) * gutter)
        let availableH = max(0, size.height - CGFloat(rows - 1) * gutter)
        var w = availableW / CGFloat(columns)
        var h = availableH / CGFloat(rows)
        if let aspect, aspect.isFinite, aspect > 0 {
            if w / h > aspect { w = h * aspect } else { h = w / aspect }
        }
        w = max(0, w.rounded(.down))
        h = max(0, h.rounded(.down))
        let gridW = CGFloat(columns) * w + CGFloat(columns - 1) * gutter
        let gridH = CGFloat(rows) * h + CGFloat(rows - 1) * gutter
        let x0 = max(0, ((size.width - gridW) / 2).rounded(.down))
        let y0 = max(0, ((size.height - gridH) / 2).rounded(.down))
        return (0..<count).map { i in
            let col = i % columns, row = i / columns
            return CGRect(x: x0 + CGFloat(col) * (w + gutter), y: y0 + CGFloat(row) * (h + gutter), width: w, height: h)
        }
    }

    /// The tile under `point` (same coordinates as `frames`), or nil in a gutter or outside the grid.
    public static func tileIndex(at point: CGPoint, frames: [CGRect]) -> Int? {
        frames.firstIndex { $0.contains(point) }
    }
}

/// How a split panel looks: grey single-channel tiles, the merge tile, tile labels. Exports take it from the view
/// ("Panel (as shown)"); labels are given by the caller (the UI's language), English by default.
public struct PanelStyle: Codable, Equatable, Sendable {
    public var grayscale = false
    public var merge = true
    public var labels = true
    /// Label per series channel index ("Ch1"…); missing entries fall back to "Ch<n>".
    public var channelLabels: [String] = []
    public var mergeLabel = "Merge"

    public init(grayscale: Bool = false, merge: Bool = true, labels: Bool = true, channelLabels: [String] = [],
                mergeLabel: String = "Merge") {
        self.grayscale = grayscale
        self.merge = merge
        self.labels = labels
        self.channelLabels = channelLabels
        self.mergeLabel = mergeLabel
    }

    public func label(_ tile: SplitTile) -> String {
        switch tile {
        case .merge: return mergeLabel
        case .channel(let c): return channelLabels.indices.contains(c) ? channelLabels[c] : "Ch\(c + 1)"
        }
    }

    enum CodingKeys: String, CodingKey { case grayscale, merge, labels, channelLabels, mergeLabel }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        grayscale = (try? c.decode(Bool.self, forKey: .grayscale)) ?? false
        merge = (try? c.decode(Bool.self, forKey: .merge)) ?? true
        labels = (try? c.decode(Bool.self, forKey: .labels)) ?? true
        channelLabels = (try? c.decode([String].self, forKey: .channelLabels)) ?? []
        mergeLabel = (try? c.decode(String.self, forKey: .mergeLabel)) ?? "Merge"
    }
}

/// One rendered tile of a panel export, with its label and the colour swatches of the label.
///
/// `@unchecked Sendable`: `CGImage` is immutable once created.
public struct PanelTile: @unchecked Sendable {
    public let image: CGImage
    public let label: String
    /// sRGB swatch colours (one for a channel, every visible channel's for the merge; none to omit).
    public let swatches: [SIMD3<Float>]

    public init(image: CGImage, label: String, swatches: [SIMD3<Float>]) {
        self.image = image
        self.label = label
        self.swatches = swatches
    }
}

/// Lays out rendered tiles as one montage image (the split view's grid), with labels and the scale bar on the
/// last tile. CPU work: run it off the main actor and outside the render actor.
public enum PanelComposer {
    /// Gutter between tiles in pixels: 2 px per export scale step.
    public static func gutter(scale: Int) -> Int { 2 * max(1, scale) }

    /// The montage's pixel size for `count` tiles of `tile` pixels.
    public static func size(count: Int, tile: CGSize, gutter: Int) -> CGSize {
        let (columns, rows) = SplitGrid.dimensions(count: count)
        guard columns > 0 else { return .zero }
        return CGSize(width: CGFloat(columns) * tile.width + CGFloat((columns - 1) * gutter),
                      height: CGFloat(rows) * tile.height + CGFloat((rows - 1) * gutter))
    }

    /// The montage of `tiles` (all the size of the first) on a `background` (white) grid; labels top left when
    /// `labels`, the scale bar on the last tile when `scaleBarPixelSize` is given. Nil without tiles.
    public static func compose(_ tiles: [PanelTile], gutter: Int, labels: Bool, scaleBarPixelSize: Double?,
                               background: CGColor = CGColor(red: 1, green: 1, blue: 1, alpha: 1)) -> CGImage? {
        HeavyWorkProbe.note("panel")
        guard let first = tiles.first else { return nil }
        let w = first.image.width, h = first.image.height
        let size = size(count: tiles.count, tile: CGSize(width: w, height: h), gutter: gutter)
        let columns = SplitGrid.dimensions(count: tiles.count).columns
        guard size.width > 0, size.height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                                  bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.setFillColor(background)
        ctx.fill(CGRect(origin: .zero, size: size))
        ctx.interpolationQuality = .none
        for (i, tile) in tiles.enumerated() {
            var image = tile.image
            if i == tiles.count - 1, let pixel = scaleBarPixelSize {
                image = ScaleBar.draw(on: image, pixelSizeMicrons: pixel)
            }
            let col = i % columns, row = i / columns
            // CoreGraphics' origin is bottom-left: row 0 is at the top.
            let rect = CGRect(x: col * (w + gutter), y: Int(size.height) - (row + 1) * h - row * gutter,
                              width: w, height: h)
            ctx.draw(image, in: rect)
            if labels { drawLabel(tile.label, swatches: tile.swatches, in: rect, context: ctx) }
        }
        return ctx.makeImage()
    }

    /// A label chip in the tile's top-left corner: dark translucent rounded box, colour swatches, white text.
    /// Sized from the tile height (as the viewer's 22-point chip on a ~500-point tile).
    public static func drawLabel(_ text: String, swatches: [SIMD3<Float>], in rect: CGRect, context ctx: CGContext,
                                 fontSize requested: CGFloat? = nil) {
        guard !text.isEmpty else { return }
        let fontSize = requested ?? max(10, (rect.height / 40).rounded())
        let font = CTFontCreateUIFontForLanguage(.emphasizedSystem, fontSize, nil)
            ?? CTFontCreateWithName("Helvetica-Bold" as CFString, fontSize, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        let textWidth = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        let pad = (fontSize * 0.72).rounded()
        let height = (fontSize * 2).rounded()
        let swatch = (fontSize * 0.82).rounded()
        let gap = (fontSize * 0.5).rounded()
        let swatchesWidth = swatches.isEmpty ? 0 : CGFloat(swatches.count) * swatch + CGFloat(swatches.count - 1) * 3 + gap
        let width = min(rect.width - pad, pad + swatchesWidth + textWidth + pad)
        let inset = (fontSize * 0.72).rounded()
        let box = CGRect(x: rect.minX + inset, y: rect.maxY - inset - height, width: max(0, width), height: height)
        ctx.saveGState()
        ctx.clip(to: rect)
        ctx.setFillColor(CGColor(red: 30 / 255, green: 30 / 255, blue: 32 / 255, alpha: 0.82))
        ctx.addPath(CGPath(roundedRect: box, cornerWidth: height * 0.3, cornerHeight: height * 0.3, transform: nil))
        ctx.fillPath()
        var x = box.minX + pad
        for c in swatches {
            ctx.setFillColor(CGColor(red: CGFloat(c.x), green: CGFloat(c.y), blue: CGFloat(c.z), alpha: 1))
            let r = CGRect(x: x, y: box.midY - swatch / 2, width: swatch, height: swatch)
            ctx.addPath(CGPath(roundedRect: r, cornerWidth: swatch * 0.22, cornerHeight: swatch * 0.22, transform: nil))
            ctx.fillPath()
            x += swatch + 3
        }
        if !swatches.isEmpty { x += gap - 3 }
        ctx.clip(to: box.insetBy(dx: 1, dy: 0))
        ctx.setFillColor(CGColor(red: 237 / 255, green: 237 / 255, blue: 240 / 255, alpha: 1))
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: x, y: box.midY - fontSize * 0.36)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }
}
