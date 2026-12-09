import SwiftUI
import AppKit
import LIFRender
import OdakCore

// The on-image analysis result (AnalysisOverlay board): numbered cell outlines, puncta markers (yellow ring, red
// ring, grey ×), the legend chip with per-class visibility, the hover tooltip, the readout's "cell n", and the status
// chips of the AnalysisStates board. Drawn with a SwiftUI `Canvas` over the canvas layers, with the viewport's own
// image → view mapping; in the split view once per tile (every tile has the same size and transform, so the paths
// are prepared once and only translated per tile).

/// Fixed marker colours (the canvas is always black): yellow #ffd60a, red #ff453a, grey × #c7c7cc.
enum AnalysisColors {
    static let yellow = Color(.sRGB, red: 1, green: 0xd6 / 255, blue: 0x0a / 255, opacity: 1)
    static let red = Color(.sRGB, red: 1, green: 0x45 / 255, blue: 0x3a / 255, opacity: 1)
    static let blackMark = Color(.sRGB, red: 0xc7 / 255, green: 0xc7 / 255, blue: 0xcc / 255, opacity: 1)
    /// Black (rejected) spots in the inspector's swatches.
    static let blackSwatch = Color(.sRGB, red: 0x8e / 255, green: 0x8e / 255, blue: 0x93 / 255, opacity: 1)
    static var yellowCG: CGColor { CGColor(srgbRed: 1, green: 0xd6 / 255, blue: 0x0a / 255, alpha: 1) }
    static var redCG: CGColor { CGColor(srgbRed: 1, green: 0x45 / 255, blue: 0x3a / 255, alpha: 1) }
    static var blackMarkCG: CGColor { CGColor(srgbRed: 0xc7 / 255, green: 0xc7 / 255, blue: 0xcc / 255, alpha: 1) }
}

/// The analysis glyph (a cell with three puncta), as a template image for the toolbar and the sidebar badge.
enum AnalysisIcon {
    @MainActor static let image: NSImage = {
        let image = NSImage(size: NSSize(width: 16, height: 16), flipped: true) { _ in
            NSColor.black.setStroke()
            let outer = NSBezierPath(ovalIn: NSRect(x: 1.7, y: 1.7, width: 12.6, height: 12.6))
            outer.lineWidth = 1.4
            outer.stroke()
            for (x, y) in [(5.8, 6.4), (10.2, 6.9), (7.6, 10.6)] {
                let dot = NSBezierPath(ovalIn: NSRect(x: x - 1.2, y: y - 1.2, width: 2.4, height: 2.4))
                dot.lineWidth = 1.3
                dot.stroke()
            }
            return true
        }
        image.isTemplate = true
        return image
    }()
}

/// The legend's "Cells" glyph: a cell blob (AnalyzeTab board, 12-unit box).
struct CellBlobGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height) / 12
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * s, y: rect.minY + y * s) }
        var path = Path()
        path.move(to: p(2, 4.5))
        path.addCurve(to: p(7.5, 1.8), control1: p(2, 2), control2: p(5, 1))
        path.addCurve(to: p(10.5, 7.6), control1: p(10, 2.6), control2: p(11, 5))
        path.addCurve(to: p(4.6, 10.6), control1: p(10, 10.2), control2: p(7, 11))
        path.addCurve(to: p(2, 4.5), control1: p(2.2, 10.2), control2: p(2, 7))
        path.closeSubpath()
        return path
    }
}

/// The ratio helper's glyph: a histogram with a dashed threshold line (AnalyzeTab board, 16-unit box).
struct ThresholdHistogramGlyph: View {
    var body: some View {
        Canvas { context, size in
            let s = min(size.width, size.height) / 16
            func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * s, y: y * s) }
            var bars = Path()
            bars.move(to: p(2, 13.5))
            bars.addLine(to: p(14, 13.5))
            for (x, top) in [(3.5, 9.0), (6, 5.5), (8.5, 3.5), (11, 8.0), (13, 10.5)] as [(CGFloat, CGFloat)] {
                bars.move(to: p(x, 13.5))
                bars.addLine(to: p(x, top))
            }
            context.stroke(bars, with: .foreground, lineWidth: 1.4 * s)
            var line = Path()
            line.move(to: p(9.8, 1.5))
            line.addLine(to: p(9.8, 14.5))
            context.stroke(line, with: .foreground, style: StrokeStyle(lineWidth: 1.4 * s, dash: [1.6 * s, 1.4 * s]))
        }
        .frame(width: 15, height: 15)
        .accessibilityHidden(true)
    }
}

/// The markers and outlines over the canvas. Observes only the overlay state, the hovered cell and the viewport.
struct AnalysisOverlayCanvas: View {
    @ObservedObject var state: AnalysisOverlayState
    @ObservedObject var hover: AnalysisHover
    @ObservedObject var viewport: ViewportModel
    /// The split view's tile count (nil: the composite).
    let tileCount: Int?
    /// The split view with every channel hidden: nothing is drawn.
    var splitEmpty = false
    let imageSize: CGSize
    @State private var cache = OverlayMarkerCache()
    @Environment(\.l10n) private var l10n

    var body: some View {
        if state.isShown, let data = state.data, !splitEmpty {
            let options = AnalysisOverlayRenderer.Options(classes: state.classes, hovered: hover.cell)
            let transform = viewport.transform
            let tiles = tileCount
            let imageSize = imageSize
            let cache = cache
            Canvas { context, size in
                let frames = AnalysisOverlayGeometry.tileFrames(tileCount: tiles, splitEmpty: false, size: size,
                                                                imageSize: imageSize)
                AnalysisOverlayRenderer.draw(data, in: context, frames: frames, transform: transform, options: options,
                                             cache: cache)
            }
            .allowsHitTesting(false)
            .accessibilityElement()
            .accessibilityLabel(l10n.format("Analysis overlay: %lld cells, %lld yellow, %lld red-only, %lld black",
                                            data.cells.count, data.yellowCount, data.redCount, data.blackCount))
            .accessibilityValue(hover.cell.flatMap { index in
                data.cells.indices.contains(index) ? data.cells[index] : nil
            }.map { cell in
                l10n.format("Cell %lld: %lld yellow, %lld red-only, %lld black", cell.id, cell.yellow, cell.red,
                            cell.black)
            } ?? "")
        }
    }
}

/// The markers' view positions (culled to the view) for the last transform, and the marker sprites for the last
/// radius, kept so redraws that do not move the image (hover, legend toggles, every split tile) reuse them. Used on
/// the main thread only (the overlay's `Canvas` draws there).
final class OverlayMarkerCache: @unchecked Sendable {
    struct Markers {
        let radius: CGFloat
        let yellow: [CGPoint]
        let red: [CGPoint]
        let black: [CGPoint]
    }

    /// Sprite pixels per point (sharp on Retina; scaled down elsewhere).
    static let spriteScale: CGFloat = 2

    private struct Key: Equatable {
        let revision: UInt64
        let series: Int
        let transform: ViewportTransform
        let size: CGSize
    }

    private var key: Key?
    private var markers: Markers?
    private var spriteRadius: CGFloat?
    private var sprites: (yellow: CGImage?, red: CGImage?, black: CGImage?) = (nil, nil, nil)
    /// How many times the positions were computed (tests).
    private(set) var builds = 0

    func markers(_ data: AnalysisOverlayData, transform t: ViewportTransform, size: CGSize) -> Markers {
        let key = Key(revision: data.revision, series: data.series, transform: t, size: size)
        if key == self.key, let markers { return markers }
        let m = AnalysisOverlayGeometry.transform(t, view: size)
        let r = AnalysisOverlayGeometry.markerRadius(scale: t.scale)
        let visible = CGRect(origin: .zero, size: size)
        let built = Markers(radius: r,
                            yellow: AnalysisOverlayGeometry.visiblePoints(data.yellow, transform: m, radius: r, visible: visible),
                            red: AnalysisOverlayGeometry.visiblePoints(data.red, transform: m, radius: r, visible: visible),
                            black: AnalysisOverlayGeometry.visiblePoints(data.black, transform: m, radius: r, visible: visible))
        self.key = key
        markers = built
        builds += 1
        return built
    }

    func sprites(radius r: CGFloat) -> (yellow: CGImage?, red: CGImage?, black: CGImage?) {
        if spriteRadius == r { return sprites }
        let s = Self.spriteScale
        sprites = (AnalysisOverlayGeometry.sprite(radius: r, color: AnalysisColors.yellowCG, cross: false, scale: s),
                   AnalysisOverlayGeometry.sprite(radius: r, color: AnalysisColors.redCG, cross: false, scale: s),
                   AnalysisOverlayGeometry.sprite(radius: r, color: AnalysisColors.blackMarkCG, cross: true, scale: s))
        spriteRadius = r
        return sprites
    }
}

enum AnalysisOverlayRenderer {
    struct Options: Equatable {
        var classes: OverlayClasses = .all
        var hovered: Int?
    }

    /// Draws every tile in `frames` (all the same size): outlines (simplified to the zoom level; one stroke for all,
    /// or only the visible cells' when zoomed in), the markers (one sprite per class stamped at the cached, culled
    /// view positions), and the numbers.
    static func draw(_ data: AnalysisOverlayData, in context: GraphicsContext, frames: [CGRect],
                     transform t: ViewportTransform, options: Options, cache: OverlayMarkerCache) {
        guard let size = frames.first?.size, size.width >= 1, size.height >= 1 else { return }
        let scale = t.scale
        let toView = AnalysisOverlayGeometry.transform(t, view: size)
        let visibleImage = AnalysisOverlayGeometry.visibleImageRect(t, view: size)
        let imageArea = CGFloat(max(data.width * data.height, 1))
        let visibleOutlines: [Int]? = visibleImage.width * visibleImage.height < imageArea / 2
            ? data.cells.indices.filter { data.cells[$0].bounds.insetBy(dx: -2, dy: -2).intersects(visibleImage) }
            : nil
        let lod = data.geometry.outlines(scale: scale)
        let markers = cache.markers(data, transform: t, size: size)
        let sprites = cache.sprites(radius: markers.radius)
        let side = AnalysisOverlayGeometry.spriteSide(radius: markers.radius)
        func resolve(_ image: CGImage?) -> GraphicsContext.ResolvedImage? {
            image.map { context.resolve(Image(decorative: $0, scale: OverlayMarkerCache.spriteScale)) }
        }
        var stamps: [(GraphicsContext.ResolvedImage, [CGPoint])] = []
        if options.classes.contains(.black), let image = resolve(sprites.black) { stamps.append((image, markers.black)) }
        if options.classes.contains(.red), let image = resolve(sprites.red) { stamps.append((image, markers.red)) }
        if options.classes.contains(.yellow), let image = resolve(sprites.yellow) { stamps.append((image, markers.yellow)) }
        var pills = Path()
        var labels: [(text: GraphicsContext.ResolvedText, center: CGPoint)] = []
        if options.classes.contains(.cells) {
            let area = CGRect(origin: .zero, size: size).insetBy(dx: -20, dy: -20)
            for cell in data.cells where AnalysisOverlayGeometry.showsLabel(cell, scale: scale) {
                let center = cell.label.applying(toView)
                guard area.contains(center) else { continue }
                pills.addRoundedRect(in: AnalysisOverlayGeometry.labelPill(cell.id, center: center),
                                     cornerSize: CGSize(width: 8.5, height: 8.5))
                labels.append((context.resolve(Text(verbatim: "\(cell.id)").font(.system(size: 12, weight: .bold))
                    .foregroundColor(.white)), center))
            }
        }
        for frame in frames where frame.width >= 1 && frame.height >= 1 {
            var tile = context
            tile.clip(to: Path(frame))
            tile.translateBy(x: frame.minX, y: frame.minY)
            if options.classes.contains(.cells) {
                var image = tile
                image.concatenate(toView)
                let width = AnalysisOverlayGeometry.outlineWidth / scale
                if let visibleOutlines {
                    for index in visibleOutlines {
                        image.stroke(Path(lod.outlines[index]), with: .color(.white.opacity(0.82)), lineWidth: width)
                    }
                } else {
                    image.stroke(Path(lod.all), with: .color(.white.opacity(0.82)), lineWidth: width)
                }
                if let hovered = options.hovered, lod.outlines.indices.contains(hovered) {
                    let path = Path(lod.outlines[hovered])
                    image.fill(path, with: .color(.white.opacity(0.06)), style: FillStyle(eoFill: true))
                    image.stroke(path, with: .color(.white), lineWidth: AnalysisOverlayGeometry.hoveredOutlineWidth / scale)
                }
            }
            for (image, points) in stamps {
                for p in points {
                    tile.draw(image, in: CGRect(x: p.x - side / 2, y: p.y - side / 2, width: side, height: side))
                }
            }
            if !labels.isEmpty {
                tile.fill(pills, with: .color(.black.opacity(0.62)))
                tile.stroke(pills, with: .color(.white.opacity(0.55)), lineWidth: 0.8)
                for label in labels { tile.draw(label.text, at: label.center, anchor: .center) }
            }
        }
    }
}

/// The hover tooltip: "Cell 7 · 903 µm²", yellow / red-only / black, total, yellow / red (AnalysisOverlay board).
struct AnalysisTooltip: View {
    @ObservedObject var state: AnalysisOverlayState
    @ObservedObject var hover: AnalysisHover
    @ObservedObject var pointer: AnalysisHoverPoint
    @ObservedObject var viewport: ViewportModel
    let tileCount: Int?
    var splitEmpty = false
    let imageSize: CGSize
    @Environment(\.l10n) private var l10n

    static let width: CGFloat = 196

    var body: some View {
        GeometryReader { geometry in
            if state.isShown, !splitEmpty, let data = state.data, let index = hover.cell,
               data.cells.indices.contains(index), let q = pointer.point {
                let frames = AnalysisOverlayGeometry.tileFrames(tileCount: tileCount, splitEmpty: false,
                                                                size: geometry.size, imageSize: imageSize)
                let frame = pointer.tile.flatMap { frames.indices.contains($0) ? frames[$0] : nil }
                    ?? frames.first ?? CGRect(origin: .zero, size: geometry.size)
                let p = q.applying(AnalysisOverlayGeometry.transform(viewport.transform, view: frame.size))
                let x = min(max(frame.minX + p.x + 16, 4), geometry.size.width - Self.width - 4)
                let y = min(max(frame.minY + p.y + 18, 4), geometry.size.height - 150)
                card(data.cells[index]).offset(x: x, y: y)
            }
        }
        .allowsHitTesting(false)
    }

    private func card(_ cell: OverlayCell) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text(l10n.format("Cell %lld", cell.id)).fontWeight(.semibold)
                Spacer(minLength: 4)
                Text(AnalysisText.area(cell.areaMicrons2, l10n: l10n)).analyzeCaption()
            }
            .padding(.bottom, 3)
            TooltipRow(kind: .yellow, title: l10n["Yellow"], value: "\(cell.yellow)")
            TooltipRow(kind: .red, title: l10n["Red-only"], value: "\(cell.red)")
            TooltipRow(kind: .black, title: l10n["Black"], value: "\(cell.black)")
            Divider().padding(.vertical, 3)
            TooltipRow(kind: nil, title: l10n["Total"], value: "\(cell.total)")
            TooltipRow(kind: nil, title: l10n["Yellow / red"], value: AnalysisText.ratio(cell.ratio, l10n: l10n))
            if !state.editing {
                // In split view a double-click opens the tile, so the hint says only what a click does there.
                Text(tileCount == nil ? l10n["Click to select · double-click to edit outline"] : l10n["Click to select"])
                    .analyzeCaption().padding(.top, 3)
            }
        }
        .font(.system(size: 12))
        .padding(EdgeInsets(top: 9, leading: 11, bottom: 9, trailing: 11))
        .frame(width: Self.width, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.45), radius: 14, y: 10)
        .accessibilityElement(children: .combine)
    }
}

private struct TooltipRow: View {
    let kind: ClassSwatch.Kind?
    let title: String
    let value: String

    var body: some View {
        HStack(spacing: 7) {
            if let kind { ClassSwatch(kind: kind) } else { Color.clear.frame(width: 9, height: 9) }
            Text(title).frame(maxWidth: .infinity, alignment: .leading)
            Text(verbatim: value).font(.system(size: 12, weight: .semibold).monospaced())
        }
        .frame(height: 18)
    }
}

/// A class's swatch: yellow or red ring, grey × (or a filled grey dot, `.blackDot`); a dark rim in light mode where it
/// sits on a light background.
struct ClassSwatch: View {
    enum Kind { case yellow, red, black, blackDot }
    let kind: Kind
    var size: CGFloat = 9
    /// On the dark canvas chrome (no rim needed).
    var onDark = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let rim = !onDark && colorScheme == .light
        Group {
            switch kind {
            case .yellow, .red:
                Circle()
                    .strokeBorder(kind == .yellow ? AnalysisColors.yellow : AnalysisColors.red, lineWidth: 2)
                    .overlay(Circle().stroke(Color.black.opacity(rim ? 0.45 : 0), lineWidth: 0.5))
            case .blackDot:
                Circle().fill(AnalysisColors.blackSwatch)
            case .black:
                Path { p in
                    p.move(to: CGPoint(x: size * 0.15, y: size * 0.15))
                    p.addLine(to: CGPoint(x: size * 0.85, y: size * 0.85))
                    p.move(to: CGPoint(x: size * 0.85, y: size * 0.15))
                    p.addLine(to: CGPoint(x: size * 0.15, y: size * 0.85))
                }
                .stroke(onDark ? AnalysisColors.blackMark : AnalysisColors.blackSwatch, lineWidth: 1.8)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Number formats shared by the tab, the tooltip and the chips.
enum AnalysisText {
    static func area(_ microns2: Double, l10n: L10n) -> String {
        l10n.format("%@ µm²", number(microns2, digits: 0, l10n: l10n))
    }

    /// "0.73", "—" without red-only puncta.
    static func ratio(_ value: Double?, l10n: L10n) -> String {
        guard let value else { return "—" }
        return number(value, digits: 2, l10n: l10n)
    }

    static func number(_ value: Double, digits: Int, l10n: L10n) -> String {
        value.formatted(.number.precision(.fractionLength(digits)).grouping(.never).locale(l10n.locale))
    }

    /// "3.2 %" (Turkish "%3,2").
    static func percent(_ value: Double, l10n: L10n) -> String {
        l10n.format("%@ %%", number(value, digits: 1, l10n: l10n))
    }

    /// "14 %" of a 0…1 fraction.
    static func wholePercent(_ fraction: Double, l10n: L10n) -> String {
        l10n.format("%@ %%", number((fraction * 100).rounded(), digits: 0, l10n: l10n))
    }

    /// "mRFP", "GFP", "Nuclei" for a channel with a role, else "Ch3".
    static func channelRoleName(_ channel: Int, roles: ChannelRoles, l10n: L10n) -> String {
        if roles.red == channel { return "mRFP" }
        if roles.green == channel { return "GFP" }
        if roles.nuclei == channel { return l10n["Nuclei"] }
        return ViewerFormat.channelName(channel, l10n: l10n)
    }
}

/// Dark chrome chip on the canvas: icon, text, optional key cap (the AnalysisStates badges, the slice hint).
private struct CanvasChip<Leading: View>: View {
    let text: String
    let key: String?
    let leading: Leading

    var body: some View {
        HStack(spacing: 7) {
            leading
            Text(text).font(.system(size: 11))
            if let key { KeyCap(key) }
        }
        .padding(.horizontal, 9)
        .frame(height: 26)
        .canvasChrome()
        .accessibilityElement(children: .combine)
    }
}

/// The overlay's chips at the canvas's top left (under the clipping and solo chips): the legend with per-class
/// toggles, "Analysis is on slice n — Go", the saturation and focus badges (AnalysisStates board).
struct AnalysisCanvasChips: View {
    @ObservedObject var state: AnalysisOverlayState
    let model: AnalysisModel
    let document: OpenDocument
    let onGoToSlice: (Int) -> Void
    @Environment(\.l10n) private var l10n

    var body: some View {
        if state.visible {
            switch state.placement {
            case .shown:
                if let data = state.data {
                    VStack(alignment: .leading, spacing: 8) {
                        AnalysisLegend(state: state, data: data)
                        AnalysisWarningChips(document: document)
                    }
                }
            case .otherSlice(let z):
                HStack(spacing: 8) {
                    Text(l10n.format("Analysis is on slice %lld", z + 1)).font(.system(size: 12))
                    Button(l10n["Go"]) { onGoToSlice(z) }
                        .buttonStyle(.plain)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color(nsColor: .controlAccentColor))
                        .help(l10n.format("Go to Slice %lld", z + 1))
                }
                .padding(.horizontal, 10)
                .frame(height: 28)
                .canvasChrome()
                .accessibilityElement(children: .contain)
            case .none, .maxProjection:
                EmptyView()
            }
        }
    }
}

/// "Analysis  ◯ Yellow 148  ◯ Red-only 203  × Black 9 | ◌ Cells 12  A".
struct AnalysisLegend: View {
    @ObservedObject var state: AnalysisOverlayState
    let data: AnalysisOverlayData
    @Environment(\.l10n) private var l10n

    var body: some View {
        HStack(spacing: 2) {
            Text(l10n["Analysis"]).font(.system(size: 12, weight: .semibold)).padding(.trailing, 6)
            LegendToggle(state: state, kind: .yellow, title: l10n["Yellow"], count: data.yellowCount,
                         help: l10n["Show yellow puncta"])
            LegendToggle(state: state, kind: .red, title: l10n["Red-only"], count: data.redCount,
                         help: l10n["Show red-only puncta"])
            LegendToggle(state: state, kind: .black, title: l10n["Black"], count: data.blackCount,
                         help: l10n["Show black (rejected) spots"])
            Rectangle().fill(.white.opacity(0.18)).frame(width: 1, height: 16).padding(.horizontal, 3)
            LegendToggle(state: state, kind: .cells, title: l10n["Cells"], count: data.cells.count,
                         help: l10n["Show cell outlines and numbers"])
            KeyCap("A").padding(.horizontal, 4)
        }
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .frame(height: 28)
        .fixedSize()
        .canvasChrome()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(l10n["Analysis overlay legend and visibility"])
    }
}

private struct LegendToggle: View {
    @ObservedObject var state: AnalysisOverlayState
    let kind: OverlayClasses
    let title: String
    let count: Int
    let help: String

    var body: some View {
        let isOn = state.classes.contains(kind)
        Button { state.toggle(kind) } label: {
            HStack(spacing: 6) {
                if kind == .cells {
                    CellBlobGlyph().stroke(lineWidth: 1.3).frame(width: 11, height: 11)
                } else {
                    ClassSwatch(kind: kind == .yellow ? .yellow : kind == .red ? .red : .black, onDark: true)
                }
                Text(title).font(.system(size: 12))
                Text(verbatim: "\(count)").font(.system(size: 11).monospaced())
            }
            .padding(.horizontal, 7)
            .frame(height: 22)
            .foregroundStyle(isOn ? Color(white: 0.93) : Color(white: 0.56))
            .background(RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(isOn ? 0.12 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel("\(title) \(count)")
        .accessibilityHint(help)
        .accessibilityAddTraits(isOn ? [.isButton, .isSelected] : .isButton)
    }
}

/// "Saturated · mRFP 3.2 %  S" and "⚠ Slice 1 / 8 · 14 %" over the canvas while the analysed slice is shown. Every
/// warning of the result, also after its banner was put aside (owner ruling R2). Observes the document only, so
/// progress ticks and parameter edits never redraw it.
struct AnalysisWarningChips: View {
    @ObservedObject var document: OpenDocument
    @Environment(\.l10n) private var l10n

    var body: some View {
        let series = document.selectedSeries
        let analysis = document.analysis(for: series)
        let roles = analysis?.roles ?? ChannelRoles()
        HStack(spacing: 8) {
            ForEach(Array((analysis?.warnings ?? []).enumerated()), id: \.offset) { _, warning in
                switch warning {
                case let .saturated(channel, percent):
                    CanvasChip(text: l10n.format("Saturated · %@ %@",
                                                 AnalysisText.channelRoleName(channel, roles: roles, l10n: l10n),
                                                 AnalysisText.percent(percent, l10n: l10n)), key: "S",
                               leading: RoundedRectangle(cornerRadius: 2).fill(ClippingLegend.aboveColor)
                                   .frame(width: 9, height: 9))
                        .help(l10n["Show Saturated Pixels"])
                case let .outOfFocus(relative, _):
                    CanvasChip(text: l10n.format("Slice %lld / %lld · %@", document.z + 1, document.seriesInfo.depth,
                                                 AnalysisText.wholePercent(relative, l10n: l10n)), key: nil,
                               leading: Image(systemName: "exclamationmark.triangle.fill")
                                   .foregroundStyle(Color.orange).font(.system(size: 10)))
                        .help(l10n["This slice looks out of focus"])
                case .noCells, .noPuncta:
                    EmptyView()
                }
            }
        }
    }
}

/// The pixel readout's "| cell 7" while the pointer is over a cell (AnalysisOverlay board). Observes the hovered
/// cell only.
struct AnalysisReadoutCell: View {
    @ObservedObject var hover: AnalysisHover
    @Environment(\.l10n) private var l10n

    var body: some View {
        if let id = hover.hovered?.id {
            Rectangle().fill(.white.opacity(0.18)).frame(width: 1, height: 14)
            HStack(spacing: 6) {
                Text(l10n["cell"]).foregroundStyle(Color(white: 0.7))
                Text(verbatim: "\(id)")
            }
            .accessibilityElement(children: .combine)
        }
    }
}

/// Toolbar: Show Analysis Overlay (A), next to Show Clipping; pressed while the overlay is on, disabled while the
/// series on screen has no analysis it can show.
struct AnalysisOverlayToggle: View {
    @ObservedObject var state: AnalysisOverlayState
    @Environment(\.l10n) private var l10n

    var body: some View {
        Toggle(isOn: $state.visible) {
            Label { Text(AppCommands.title(AnalysisCommandID.toggleOverlay, l10n)) } icon: {
                Image(nsImage: AnalysisIcon.image)
            }
        }
        .toggleStyle(.button)
        .labelStyle(.iconOnly)
        .disabled(!state.isAvailable)
        .help(AppCommands.help(AnalysisCommandID.toggleOverlay, l10n))
        .accessibilityLabel(AppCommands.title(AnalysisCommandID.toggleOverlay, l10n))
    }
}

/// The sidebar's "analysed" badge: the analysis glyph, with "Analysed · 12 cells" as its tooltip.
struct AnalysedBadge: View {
    @ObservedObject var badges: AnalysisBadges
    let index: Int
    let onAccent: Bool
    @Environment(\.l10n) private var l10n

    var body: some View {
        if let cells = badges.cells[index] {
            let text = cells == 1 ? l10n["Analysed · 1 cell"] : l10n.format("Analysed · %lld cells", cells)
            Image(nsImage: AnalysisIcon.image)
                .renderingMode(.template)
                .resizable()
                .frame(width: 14, height: 14)
                .foregroundStyle(onAccent ? Color.white : Color.accentColor)
                .help(text)
                .accessibilityLabel(text)
        }
    }
}

extension View {
    /// 11-point secondary text (captions, hints, units).
    func analyzeCaption() -> some View {
        font(.system(size: 11)).foregroundStyle(.secondary)
    }
}
