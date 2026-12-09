import SwiftUI
import AppKit
import LIFKit
import LIFRender
import OdakCore

// The split-channel view (SplitView board): a band above the grid with the view's options and the zoom control,
// the tile grid (the canvas, `CanvasNSView`, in split mode) with a label per tile and the scale bar on the last
// tile, and a band below with the pixel readout. Zoom, pan, Z and projection are shared by every tile.

/// The toolbar's Composite | Split control (next to Slice | Max projection).
struct ViewModePicker: View {
    @ObservedObject var model: WindowModel
    @ObservedObject var document: OpenDocument
    @Environment(\.l10n) private var l10n

    var body: some View {
        Picker(l10n["View mode"], selection: Binding(get: { document.viewMode },
                                                    set: { mode in if mode != document.viewMode { model.toggleSplit() } })) {
            Text(l10n["Composite"]).tag(ViewMode.composite)
            Text(l10n["Split"]).tag(ViewMode.split)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .disabled(model.isMultiSelect)
        .help(AppCommands.help(CommandID.splitChannels, l10n))
        .accessibilityLabel(l10n["View mode"])
    }
}

struct ViewModePickerDisabled: View {
    @Environment(\.l10n) private var l10n

    var body: some View {
        Picker(l10n["View mode"], selection: .constant(ViewMode.composite)) {
            Text(l10n["Composite"]).tag(ViewMode.composite)
            Text(l10n["Split"]).tag(ViewMode.split)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .disabled(true)
    }
}

/// The band above the split view's grid: the view's options, the clipping and solo chips, the zoom control.
struct SplitTopBand: View {
    let model: WindowModel
    let document: OpenDocument
    let tileCount: Int

    var body: some View {
        HStack(spacing: 8) {
            ViewThatFits(in: .horizontal) {
                SplitOptionsBar(model: model, document: document, tileCount: tileCount, compact: false)
                SplitOptionsBar(model: model, document: document, tileCount: tileCount, compact: true)
            }
            .layoutPriority(1)
            CanvasStatusChips(document: document, clipping: model.clipping) { model.exitSolo() }
            Spacer(minLength: 0)
            ZoomCapsule(viewport: model.viewport)
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
        .clipped()
    }
}

/// The band below the split view's grid: the pixel readout of the visible channels and a hint.
struct SplitBottomBand: View {
    @ObservedObject var document: OpenDocument
    @ObservedObject var probe: PixelProbe
    var analysisHover: AnalysisHover? = nil
    @Environment(\.l10n) private var l10n

    var body: some View {
        HStack(spacing: 10) {
            if let readout = probe.readout {
                let settings = document.currentSettings
                PixelReadoutView(readout: readout, channels: settings.indices.filter { settings[$0].visible },
                                 analysisHover: analysisHover)
            }
            Spacer(minLength: 8)
            Text(l10n["Zoom, pan and Z move every tile · double-click a tile to solo it"])
                .font(.system(size: 11))
                .foregroundStyle(Color(white: 0.63))
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        .allowsHitTesting(false)
    }
}

/// Every channel hidden in the split view: a centred sentence instead of an empty grid.
struct SplitEmptyMessage: View {
    @Environment(\.l10n) private var l10n

    var body: some View {
        ZStack {
            Color.black
            Text(l10n["All channels are hidden. Turn one on in the inspector to fill the grid."])
                .font(.system(size: 13))
                .foregroundStyle(Color(white: 0.63))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
                .padding()
        }
        .allowsHitTesting(false)
    }
}

/// "Split 2 × 2 [Grayscale] [Merge] [Labels] ⌥⌘G": the split view's options (SplitView board). `compact` shows the
/// toggles as icons only (narrow windows).
struct SplitOptionsBar: View {
    let model: WindowModel
    @ObservedObject var document: OpenDocument
    let tileCount: Int
    let compact: Bool
    @Environment(\.l10n) private var l10n

    var body: some View {
        let grid = SplitGrid.dimensions(count: tileCount)
        HStack(spacing: 2) {
            if !compact {
                Text(l10n["Split"]).font(.system(size: 12, weight: .semibold)).padding(.trailing, 6)
                Text(verbatim: tileCount > 0 ? "\(grid.rows) × \(grid.columns)" : "—")
                    .font(.system(size: 11).monospaced())
                    .foregroundStyle(Color(white: 0.71))
                    .padding(.trailing, 6)
                    .accessibilityLabel(l10n.format("%lld tiles", tileCount))
            }
            SplitToggleChip(title: l10n["Grayscale"], symbol: "circle.lefthalf.filled", isOn: document.splitGrayscale,
                            compact: compact, help: l10n["Show single channels in grey; the merge stays in colour"]) {
                model.toggleSplitGrayscale()
            }
            SplitToggleChip(title: l10n["Merge"], symbol: "camera.filters", isOn: document.splitShowsMerge,
                            compact: compact, help: l10n["Show the merged tile last"]) {
                model.toggleSplitMerge()
            }
            SplitToggleChip(title: l10n["Labels"], symbol: "tag", isOn: document.splitShowsLabels,
                            compact: compact, help: l10n["Show channel names on tiles"]) {
                model.toggleSplitLabels()
            }
            if !compact {
                KeyCap("⌥⌘G").foregroundStyle(Color(white: 0.82)).padding(.horizontal, 4)
                    .help(AppCommands.help(CommandID.splitChannels, l10n))
            }
        }
        .padding(.leading, compact ? 4 : 10)
        .padding(.trailing, 4)
        .frame(height: 28)
        .fixedSize()
        .canvasChrome()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(l10n["Split view options"])
    }
}

/// One of the split view's on/off chips: pressed (light fill, white) when on, grey when off.
struct SplitToggleChip: View {
    let title: String
    let symbol: String
    let isOn: Bool
    let compact: Bool
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 11))
                if !compact { Text(title).font(.system(size: 12)) }
            }
            .padding(.horizontal, 7)
            .frame(height: 22)
            .foregroundStyle(isOn ? Color(white: 0.93) : Color(white: 0.56))
            .background(RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(isOn ? 0.14 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isOn ? [.isButton, .isSelected] : .isButton)
    }
}

/// Labels on the tiles (top left) and the scale bar on the last tile, laid out with the canvas's own grid rule.
struct SplitTileOverlay: View {
    @ObservedObject var document: OpenDocument
    @ObservedObject var viewport: ViewportModel
    let tiles: [SplitTile]
    let imageSize: CGSize
    let pixelSizeMicrons: Double
    let showScaleBar: Bool
    @Environment(\.l10n) private var l10n

    var body: some View {
        GeometryReader { geometry in
            let aspect = imageSize.height > 0 ? imageSize.width / imageSize.height : nil
            let frames = SplitGrid.frames(count: tiles.count, in: geometry.size, gutter: SplitGrid.gutter,
                                          aspect: aspect)
            let settings = document.currentSettings
            ZStack(alignment: .topLeading) {
                if document.splitShowsLabels {
                    ForEach(Array(zip(tiles, frames).enumerated()), id: \.offset) { _, pair in
                        let frame = pair.1
                        if frame.width >= 72, frame.height >= 40 {
                            TileLabel(text: label(pair.0), colors: swatches(pair.0, settings))
                                .frame(maxWidth: frame.width - 16, alignment: .leading)
                                .fixedSize(horizontal: false, vertical: true)
                                .offset(x: frame.minX + 8, y: frame.minY + 8)
                        }
                    }
                }
                if showScaleBar, let last = frames.last, last.width >= 60, last.height >= 40 {
                    ScaleBarOverlay(pixelSizeMicrons: pixelSizeMicrons, viewport: viewport)
                        .frame(width: last.width - 28, height: last.height - 24, alignment: .bottomTrailing)
                        .offset(x: last.minX + 14, y: last.minY + 12)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
        }
    }

    private func label(_ tile: SplitTile) -> String {
        switch tile {
        case .merge: return l10n["Merge"]
        case .channel(let c): return ViewerFormat.channelName(c, l10n: l10n)
        }
    }

    /// The channel's colour (kept in Grayscale, so the tile says which channel it is); every visible channel's for
    /// the merge.
    private func swatches(_ tile: SplitTile, _ settings: [ChannelSettings]) -> [SIMD3<Float>] {
        switch tile {
        case .channel(let c):
            return settings.indices.contains(c) ? [ViewerFormat.swatch(settings[c])] : []
        case .merge:
            return settings.filter(\.visible).map(ViewerFormat.swatch)
        }
    }
}

/// A tile's label: swatches and name in a small dark chip (22 points, 11-point semibold).
struct TileLabel: View {
    let text: String
    let colors: [SIMD3<Float>]

    var body: some View {
        HStack(spacing: 6) {
            HStack(spacing: 3) {
                ForEach(Array(colors.enumerated()), id: \.offset) { _, c in
                    RoundedRectangle(cornerRadius: 2).fill(Color(rgb: c)).frame(width: 9, height: 9)
                }
            }
            Text(text).font(.system(size: 11, weight: .semibold)).lineLimit(1).truncationMode(.tail)
        }
        .padding(.horizontal, 8)
        .frame(height: 22)
        .canvasChrome()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }
}
