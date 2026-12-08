import SwiftUI
import AppKit
import LIFRender
import OdakCore

// The on-image analysis result (AnalysisOverlay board): numbered cell outlines, puncta markers (yellow ring, red
// ring, grey ×), the legend chip with per-class visibility, the hover tooltip, and the status chips of the
// AnalysisStates board. Drawn with a SwiftUI `Canvas` over the canvas layers, with the viewport's own image → view
// mapping; in the split view once per tile.

/// Fixed marker colours (the canvas is always black): yellow #ffd60a, red #ff453a, grey × #c7c7cc.
enum AnalysisColors {
    static let yellow = Color(.sRGB, red: 1, green: 0xd6 / 255, blue: 0x0a / 255, opacity: 1)
    static let red = Color(.sRGB, red: 1, green: 0x45 / 255, blue: 0x3a / 255, opacity: 1)
    static let blackMark = Color(.sRGB, red: 0xc7 / 255, green: 0xc7 / 255, blue: 0xcc / 255, opacity: 1)
    /// Black (rejected) spots in the inspector's swatches.
    static let blackSwatch = Color(.sRGB, red: 0x8e / 255, green: 0x8e / 255, blue: 0x93 / 255, opacity: 1)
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

/// The markers and outlines over the canvas. Observes only the overlay state, the hovered cell and the viewport.
struct AnalysisOverlayCanvas: View {
    @ObservedObject var state: AnalysisOverlayState
    @ObservedObject var hover: AnalysisHover
    @ObservedObject var viewport: ViewportModel
    /// The split view's tile count (nil: the composite).
    let tileCount: Int?
    let imageSize: CGSize

    var body: some View {
        if state.isShown, let data = state.data {
            let options = AnalysisOverlayRenderer.Options(yellow: state.showYellow, red: state.showRed,
                                                          black: state.showBlack, cells: state.showCells,
                                                          hovered: hover.cell)
            let transform = viewport.transform
            let tiles = tileCount
            let aspect = imageSize.height > 0 ? imageSize.width / imageSize.height : nil
            Canvas { context, size in
                let frames = tiles.map { SplitGrid.frames(count: $0, in: size, gutter: SplitGrid.gutter, aspect: aspect) }
                    ?? [CGRect(origin: .zero, size: size)]
                for frame in frames where frame.width >= 1 && frame.height >= 1 {
                    var tile = context
                    tile.clip(to: Path(frame))
                    tile.translateBy(x: frame.minX, y: frame.minY)
                    AnalysisOverlayRenderer.draw(data, in: &tile, size: frame.size, transform: transform, options: options)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

enum AnalysisOverlayRenderer {
    struct Options: Equatable {
        var yellow = true, red = true, black = true, cells = true
        var hovered: Int?
    }

    /// Draws one tile: outlines (one stroke for all, image space), numbers, then each marker class as one path.
    static func draw(_ data: AnalysisOverlayData, in context: inout GraphicsContext, size: CGSize,
                     transform t: ViewportTransform, options: Options) {
        let scale = t.scale
        let toView = AnalysisOverlayGeometry.transform(t, view: size)
        let visible = CGRect(origin: .zero, size: size)
        if options.cells {
            var image = context
            image.concatenate(toView)
            image.stroke(Path(data.allOutlines), with: .color(.white.opacity(0.82)),
                         lineWidth: AnalysisOverlayGeometry.outlineWidth / scale)
            if let hovered = options.hovered, data.outlines.indices.contains(hovered) {
                let path = Path(data.outlines[hovered])
                image.fill(path, with: .color(.white.opacity(0.06)), style: FillStyle(eoFill: true))
                image.stroke(path, with: .color(.white), lineWidth: AnalysisOverlayGeometry.hoveredOutlineWidth / scale)
            }
        }
        let r = AnalysisOverlayGeometry.markerRadius(scale: scale)
        let ring = StrokeStyle(lineWidth: AnalysisOverlayGeometry.ringWidth)
        if options.black {
            context.stroke(Path(AnalysisOverlayGeometry.crosses(data.black, transform: toView, radius: r, visible: visible)),
                           with: .color(AnalysisColors.blackMark), style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
        }
        if options.red {
            context.stroke(Path(AnalysisOverlayGeometry.rings(data.red, transform: toView, radius: r, visible: visible)),
                           with: .color(AnalysisColors.red), style: ring)
        }
        if options.yellow {
            context.stroke(Path(AnalysisOverlayGeometry.rings(data.yellow, transform: toView, radius: r, visible: visible)),
                           with: .color(AnalysisColors.yellow), style: ring)
        }
        guard options.cells else { return }
        var pills = Path()
        var labels: [(Int, CGPoint)] = []
        for cell in data.cells where AnalysisOverlayGeometry.showsLabel(cell, scale: scale) {
            let center = cell.label.applying(toView)
            guard visible.insetBy(dx: -20, dy: -20).contains(center) else { continue }
            pills.addRoundedRect(in: AnalysisOverlayGeometry.labelPill(cell.id, center: center),
                                 cornerSize: CGSize(width: 8.5, height: 8.5))
            labels.append((cell.id, center))
        }
        context.fill(pills, with: .color(.black.opacity(0.62)))
        context.stroke(pills, with: .color(.white.opacity(0.55)), lineWidth: 0.8)
        for (id, center) in labels {
            context.draw(Text(verbatim: "\(id)").font(.system(size: 12, weight: .bold)).foregroundColor(.white),
                         at: center, anchor: .center)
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
    let imageSize: CGSize
    @Environment(\.l10n) private var l10n

    static let width: CGFloat = 196

    var body: some View {
        GeometryReader { geometry in
            if state.isShown, let data = state.data, let index = hover.cell, data.cells.indices.contains(index),
               let q = pointer.point {
                let cell = data.cells[index]
                let frame = tileFrame(in: geometry.size)
                let p = q.applying(AnalysisOverlayGeometry.transform(viewport.transform, view: frame.size))
                let x = min(max(frame.minX + p.x + 16, 4), geometry.size.width - Self.width - 4)
                let y = min(max(frame.minY + p.y + 18, 4), geometry.size.height - 150)
                card(cell)
                    .offset(x: x, y: y)
            }
        }
        .allowsHitTesting(false)
    }

    private func tileFrame(in size: CGSize) -> CGRect {
        guard let count = tileCount else { return CGRect(origin: .zero, size: size) }
        let aspect = imageSize.height > 0 ? imageSize.width / imageSize.height : nil
        let frames = SplitGrid.frames(count: count, in: size, gutter: SplitGrid.gutter, aspect: aspect)
        if let tile = pointer.tile, frames.indices.contains(tile) { return frames[tile] }
        return frames.first ?? CGRect(origin: .zero, size: size)
    }

    private func card(_ cell: OverlayCell) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text(l10n.format("Cell %lld", cell.id)).fontWeight(.semibold)
                Spacer(minLength: 4)
                Text(AnalysisText.area(cell.areaMicrons2, l10n: l10n)).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            .padding(.bottom, 3)
            row(AnyView(ClassSwatch(kind: .yellow)), l10n["Yellow"], "\(cell.yellow)")
            row(AnyView(ClassSwatch(kind: .red)), l10n["Red-only"], "\(cell.red)")
            row(AnyView(ClassSwatch(kind: .black)), l10n["Black"], "\(cell.black)")
            Divider().padding(.vertical, 3)
            row(AnyView(Color.clear.frame(width: 9, height: 9)), l10n["Total"], "\(cell.total)")
            row(AnyView(Color.clear.frame(width: 9, height: 9)), l10n["Yellow / red"],
                AnalysisText.ratio(cell.ratio, l10n: l10n))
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

    private func row(_ icon: AnyView, _ title: String, _ value: String) -> some View {
        HStack(spacing: 7) {
            icon
            Text(title).frame(maxWidth: .infinity, alignment: .leading)
            Text(verbatim: value).font(.system(size: 12, weight: .semibold).monospacedDigit())
        }
        .frame(height: 18)
    }
}

/// A class's swatch: yellow or red ring, grey ×; a dark rim in light mode where it sits on a light background.
struct ClassSwatch: View {
    enum Kind { case yellow, red, black }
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
                        AnalysisWarningChips(model: model, document: document)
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
            LegendToggle(icon: AnyView(ClassSwatch(kind: .yellow, onDark: true)), title: l10n["Yellow"],
                         count: data.yellowCount, isOn: $state.showYellow, help: l10n["Show yellow puncta"])
            LegendToggle(icon: AnyView(ClassSwatch(kind: .red, onDark: true)), title: l10n["Red-only"],
                         count: data.redCount, isOn: $state.showRed, help: l10n["Show red-only puncta"])
            LegendToggle(icon: AnyView(ClassSwatch(kind: .black, onDark: true)), title: l10n["Black"],
                         count: data.blackCount, isOn: $state.showBlack, help: l10n["Show black (rejected) spots"])
            Rectangle().fill(.white.opacity(0.18)).frame(width: 1, height: 16).padding(.horizontal, 3)
            LegendToggle(icon: AnyView(Image(systemName: "circle.dashed").font(.system(size: 10))),
                         title: l10n["Cells"], count: data.cells.count, isOn: $state.showCells,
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
    let icon: AnyView
    let title: String
    let count: Int
    @Binding var isOn: Bool
    let help: String

    var body: some View {
        Button { isOn.toggle() } label: {
            HStack(spacing: 6) {
                icon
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

/// "Saturated · mRFP 3.2 %  S" and "⚠ Slice 1 / 8 · 14 %" over the canvas while the analysed slice is shown.
struct AnalysisWarningChips: View {
    @ObservedObject var model: AnalysisModel
    @ObservedObject var document: OpenDocument
    @Environment(\.l10n) private var l10n

    var body: some View {
        let series = document.selectedSeries
        let warnings = model.warnings(for: series)
        let roles = document.analysis(for: series)?.roles ?? ChannelRoles()
        HStack(spacing: 8) {
            ForEach(Array(warnings.enumerated()), id: \.offset) { _, warning in
                switch warning {
                case let .saturated(channel, percent):
                    let name = AnalysisText.channelRoleName(channel, roles: roles, l10n: l10n)
                    HStack(spacing: 7) {
                        RoundedRectangle(cornerRadius: 2).fill(ClippingLegend.aboveColor).frame(width: 9, height: 9)
                        Text(l10n.format("Saturated · %@ %@", name, AnalysisText.percent(percent, l10n: l10n)))
                            .font(.system(size: 11))
                        KeyCap("S")
                    }
                    .padding(.horizontal, 9)
                    .frame(height: 26)
                    .canvasChrome()
                    .help(l10n["Show Saturated Pixels"])
                    .accessibilityElement(children: .combine)
                case let .outOfFocus(relative, _):
                    HStack(spacing: 7) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.orange)
                            .font(.system(size: 10))
                        Text(l10n.format("Slice %lld / %lld · %@", document.z + 1, document.seriesInfo.depth,
                                         AnalysisText.wholePercent(relative, l10n: l10n)))
                            .font(.system(size: 11))
                    }
                    .padding(.horizontal, 9)
                    .frame(height: 26)
                    .canvasChrome()
                    .help(l10n["This slice looks out of focus"])
                    .accessibilityElement(children: .combine)
                case .noCells, .noPuncta:
                    EmptyView()
                }
            }
        }
    }
}

extension AnalysisText {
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

/// Toolbar: Show Analysis Overlay (A), next to Show Clipping; pressed while the overlay is on, disabled while the
/// series on screen has no analysis.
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
