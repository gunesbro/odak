import SwiftUI
import AppKit
import LIFKit
import LIFRender
import OdakCore

// MARK: - Channels tab

/// The inspector's Channels tab: one card per channel, then the Composite and Scale bar rows.
/// Observes the document (settings, Z, series) and the histograms; rendered frames never reach it.
struct ChannelsTab: View {
    @ObservedObject var document: OpenDocument
    @ObservedObject var histograms: HistogramStore
    let panel: ChannelPanelModel
    /// The clipping overlay's numbers (published only when they change by 0.01 %).
    @ObservedObject var clipping: ClippingReadout
    @AppStorage("showScaleBar") private var showScaleBar = true
    @Environment(\.l10n) private var l10n

    var body: some View {
        let series = document.seriesInfo
        let plane = HistogramStore.Plane(series: document.selectedSeries, z: document.z,
                                         projected: document.projection == .max && series.depth > 1)
        ScrollView {
            VStack(spacing: 8) {
                ForEach(series.channels.indices, id: \.self) { c in
                    ChannelCard(document: document, channel: c, bins: histograms.plane == plane ? histograms.bins[c] : nil,
                                computingProjection: histograms.plane == plane && histograms.isComputingProjection,
                                panel: panel,
                                clip: document.clippingOverlay ? clipping.stats?.channels[c] : nil)
                }
                VStack(alignment: .leading, spacing: 8) {
                    // In the split view the canvas's Merge chip takes this row's place.
                    if document.viewMode == .composite {
                        Toggle(isOn: Binding(get: { panel.isComposite(in: document) },
                                             set: { panel.setComposite($0, in: document) })) {
                            Text(l10n["Merge channels (composite)"])
                        }
                        .help(l10n["Off: show the first visible channel alone"])
                        .disabled(series.channels.count < 2)
                    }
                    HStack {
                        Toggle(l10n["Scale bar"], isOn: $showScaleBar)
                            .help(l10n["Show Scale Bar (⇧⌘B)"])
                        Spacer(minLength: 8)
                        if series.pixelSizeMicrons.x.isFinite, series.pixelSizeMicrons.x > 0 {
                            Text(verbatim: ViewerFormat.microns(series.pixelSizeMicrons.x, digits: 3, locale: l10n.locale) + "/px")
                                .font(.system(size: 11).monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .toggleStyle(.checkbox)
                .font(.system(size: 12))
                .padding(.horizontal, 4)
                .padding(.top, 6)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .task(id: plane) {
            await histograms.load(file: document.file, plane: plane)
        }
    }
}

// MARK: - Card

/// One channel: visibility, colour, histogram with the min/max handles on it, Min/Max/Gamma fields, gamma
/// slider, Auto and Reset, and the channel context menu.
struct ChannelCard: View {
    @ObservedObject var document: OpenDocument
    let channel: Int
    let bins: [Int]?
    /// The max-projection histogram is still being computed (the plane's is shown meanwhile).
    var computingProjection = false
    let panel: ChannelPanelModel
    /// Clipped fractions of this channel while the clipping overlay is on.
    var clip: ClippingStats.Channel? = nil
    @Environment(\.l10n) private var l10n
    @State private var throttle = ChannelThrottle()
    @State private var autoRunning = false
    /// Identifies this card to the shared colour panel.
    @State private var colourOwner = UUID()

    private var settings: ChannelSettings { document.currentSettings[channel] }
    private var info: LIFChannel { document.seriesInfo.channels[channel] }
    private var topValue: Int { (1 << min(max(info.bitDepth, 1), 16)) - 1 }
    private var name: String { ViewerFormat.channelName(channel, l10n: l10n) }

    /// The solo channel when it is another one and this channel is hidden by it (the card is collapsed).
    private var mutedBySolo: Int? {
        guard let solo = document.soloedChannel, solo != channel, !settings.visible else { return nil }
        return solo
    }

    var body: some View {
        let s = settings
        let swatch = Color(rgb: ViewerFormat.swatch(s))
        let muted = mutedBySolo
        VStack(alignment: .leading, spacing: 9) {
            header(s, swatch: swatch, muted: muted != nil)
            if let muted {
                Text(l10n.format("Hidden while %@ is solo · Esc to exit", ViewerFormat.channelName(muted, l10n: l10n)))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            } else {
                controls(s, swatch: swatch)
            }
        }
        .padding(EdgeInsets(top: 10, leading: 12, bottom: muted != nil ? 10 : 12, trailing: 12))
        .background(CardBackground())
        .opacity(s.visible || muted != nil ? 1 : 0.6)
        .contextMenu { contextMenu(s) }
        .onDisappear {
            throttle.end()
            ColourPanelBridge.shared.release(owner: colourOwner)
        }
        .onChange(of: document.selectedSeries) { ColourPanelBridge.shared.release(owner: colourOwner) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(name)
    }

    @ViewBuilder
    private func controls(_ s: ChannelSettings, swatch: Color) -> some View {
        HistogramRangeView(bins: bins, color: swatch, minValue: s.min, maxValue: s.max, topValue: topValue,
                           channelName: name, clippingTint: clip != nil,
                           onChange: { lo, hi in throttle.submit(ChannelEdit(document: document, series: document.selectedSeries, channel: channel,
                                                                           min: lo, max: hi)) },
                           onEnd: { throttle.end() },
                           onReset: { lo, hi in try? document.setChannel(channel, min: lo, max: hi) })
            .frame(height: 52)
            .overlay(alignment: .topTrailing) {
                if computingProjection {
                    ProgressView().controlSize(.mini).padding(4)
                        .help(l10n["Computing the max projection histogram…"])
                        .accessibilityLabel(l10n["Computing the max projection histogram…"])
                }
            }
        rangeFields(s)
        gammaRow(s)
        HStack(spacing: 6) {
            Button(l10n["Auto"]) { runAuto() }
                .controlSize(.small)
                .disabled(autoRunning)
                .help(l10n["Stretch the range to the 0.1–99.9 % percentiles of this slice"])
            Button(l10n["Reset"]) { reset() }
                .controlSize(.small)
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help(l10n["Full range and gamma 1"])
            Spacer()
            if channel < 9 {
                KeyCap("⌘\(channel + 1)")
                    .foregroundStyle(.secondary)
                    .help(l10n.format("Show or hide %@ (⌘%lld)", name, channel + 1))
            }
        }
    }

    // MARK: Parts

    private func header(_ s: ChannelSettings, swatch: Color, muted: Bool) -> some View {
        HStack(spacing: 9) {
            Toggle(isOn: Binding(get: { s.visible }, set: {
                panel.setVisible(channel, $0, in: document, option: NSEvent.modifierFlags.contains(.option))
            })) {
                HStack(spacing: 8) {
                    RoundedRectangle(cornerRadius: 3).fill(swatch).frame(width: 12, height: 12)
                        .opacity(muted ? 0.45 : 1)
                        .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.5))
                    Text(verbatim: name).font(.system(size: 13, weight: .semibold))
                    Text(l10n.format("%lld bit", info.bitDepth))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.checkbox)
            .help(l10n.format("Show or hide %@ (⌘%lld); ⌥-click to solo", name, channel + 1))
            Spacer(minLength: 4)
            soloButton
            colourMenu(s)
        }
    }

    /// Solo (pressed while this channel is the solo channel); the same as ⌥-clicking the checkbox.
    private var soloButton: some View {
        let soloed = document.soloedChannel == channel
        return Button { panel.solo(channel, in: document) } label: {
            Text(l10n["Solo"])
                .font(.system(size: 11))
                .padding(.horizontal, 7)
                .frame(height: 22)
                .foregroundStyle(soloed ? Color.white : Color.secondary)
                .background(RoundedRectangle(cornerRadius: 5)
                    .fill(soloed ? Color.accentColor : Color.clear))
                .overlay(RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(soloed ? Color.clear : Color.secondary.opacity(0.5), lineWidth: 0.5))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(channel < 9 ? l10n.format("Solo Channel (⌥⌘%lld)", channel + 1) : l10n["Solo Channel"])
        .accessibilityLabel(l10n.format("Solo %@", name))
        .accessibilityAddTraits(soloed ? .isSelected : [])
    }

    private func colourMenu(_ s: ChannelSettings) -> some View {
        Menu {
            colourItems(s)
        } label: {
            Text(s.customColor == nil ? ViewerFormat.lutName(s.lut, l10n: l10n) : l10n["Custom"])
                .font(.system(size: 11))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .foregroundStyle(.secondary)
        .help(l10n.format("%@ colour", name))
        .accessibilityLabel(l10n.format("%@ colour", name))
    }

    @ViewBuilder
    private func colourItems(_ s: ChannelSettings) -> some View {
        ForEach(LUTPreset.allCases, id: \.self) { preset in
            Toggle(ViewerFormat.lutName(preset, l10n: l10n), isOn: Binding(
                get: { s.customColor == nil && s.lut == preset },
                set: { if $0 { try? document.setChannel(channel, lut: preset) } }))
        }
        Divider()
        Button(l10n["Custom…"]) { openColourPanel(s) }
        Divider()
        // Whole-series palettes (colour-blind safe first); they recolour every visible channel.
        Section(l10n["Palettes (all visible channels)"]) {
            PaletteButtons(document: document, l10n: l10n)
        }
    }

    private func rangeFields(_ s: ChannelSettings) -> some View {
        // Each label is kept on one line with its field; only the spacers give way in a narrow card.
        HStack(spacing: 0) {
            HStack(spacing: 4) {
                Text(l10n["Min"]).fixedSize()
                IntField(value: s.min, range: 0...topValue, label: l10n.format("%@ minimum", name)) {
                    try? document.setChannel(channel, min: $0)
                }
            }
            Spacer(minLength: 6)
            if let clip {
                let low = ViewerFormat.percent(clip.below, locale: l10n.locale)
                let high = ViewerFormat.percent(clip.atOrAbove, locale: l10n.locale)
                Text(verbatim: "▼ \(low)  ▲ \(high)")
                    .font(.system(size: 11).monospacedDigit())
                    .lineLimit(1)
                    .fixedSize()
                    .help(l10n.format("%@ of pixels below min, %@ at or above max", low, high))
                    .accessibilityLabel(l10n.format("Clipping: %@ of pixels below min, %@ at or above max", low, high))
                Spacer(minLength: 6)
            }
            HStack(spacing: 4) {
                Text(l10n["Max"]).fixedSize()
                IntField(value: s.max, range: 0...topValue, label: l10n.format("%@ maximum", name)) {
                    try? document.setChannel(channel, max: $0)
                }
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
    }

    private func gammaRow(_ s: ChannelSettings) -> some View {
        HStack(spacing: 8) {
            Text(l10n["Gamma"])
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize()
            GammaSlider(gamma: s.gamma, label: l10n.format("%@ gamma", name),
                        onChange: { throttle.submit(ChannelEdit(document: document, series: document.selectedSeries, channel: channel, gamma: $0)) },
                        onEnd: { throttle.end() })
            GammaField(value: s.gamma, label: l10n.format("%@ gamma", name)) {
                try? document.setChannel(channel, gamma: $0)
            }
        }
    }

    @ViewBuilder
    private func contextMenu(_ s: ChannelSettings) -> some View {
        Toggle(l10n["Solo"], isOn: Binding(get: { document.soloedChannel == channel },
                                           set: { _ in panel.solo(channel, in: document) }))
        Button(l10n["Hide Others"]) { panel.hideOthers(channel, in: document) }
        Divider()
        Button(l10n["Reset"]) { reset() }
        Button(l10n["Auto Contrast"]) { runAuto() }
        Menu(l10n["Colour"]) { colourItems(s) }
        Divider()
        Button(l10n["Copy Settings"]) { ChannelClipboard.copy(s) }
        Button(l10n["Paste Settings"]) {
            guard let pasted = ChannelClipboard.paste() else { return }
            try? document.setChannel(channel, lut: pasted.lut, customColor: pasted.customColor,
                                     min: pasted.min, max: pasted.max, gamma: pasted.gamma, action: .paste)
        }
        .disabled(!ChannelClipboard.hasSettings)
    }

    // MARK: Actions

    private func reset() {
        try? document.setChannel(channel, min: 0, max: topValue, gamma: 1, action: .reset)
    }

    private func runAuto() {
        autoRunning = true
        Task {
            try? await document.autoContrast(channel: channel)
            autoRunning = false
        }
    }

    private func openColourPanel(_ s: ChannelSettings) {
        let c = s.color
        let initial = NSColor(srgbRed: CGFloat(c.x), green: CGFloat(c.y), blue: CGFloat(c.z), alpha: 1)
        let document = self.document, channel = self.channel, throttle = self.throttle
        let series = document.selectedSeries
        ColourPanelBridge.shared.open(owner: colourOwner, document: document, initial: initial) { colour in
            guard let rgb = colour.usingColorSpace(.sRGB) else { return }
            // The colour panel has no drag start or end: consecutive colours of this channel are one undo step.
            throttle.submit(ChannelEdit(document: document, series: series, channel: channel,
                                        customColor: SIMD3(Float(rgb.redComponent), Float(rgb.greenComponent),
                                                           Float(rgb.blueComponent)),
                                        coalescing: "colour-panel-\(series)-\(channel)"),
                            batch: false)
        }
    }
}

/// The card's raised background: white on the light sidebar, a lighter grey in dark mode, with a hairline.
private struct CardBackground: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        RoundedRectangle(cornerRadius: 9, style: .continuous)
            .fill(colorScheme == .dark ? Color.white.opacity(0.07) : Color.white)
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5))
    }
}

// MARK: - Coalesced edits

/// One change of a channel's settings during a drag.
struct ChannelEdit {
    let document: OpenDocument
    /// The series the edit was made for; it is dropped if another series is shown by the time it applies.
    let series: Int
    let channel: Int
    var min: Int? = nil
    var max: Int? = nil
    var gamma: Float? = nil
    var customColor: SIMD3<Float>? = nil
    /// Undo coalescing key (edits without a drag start/end, e.g. the colour panel).
    var coalescing: String? = nil

    @MainActor
    func apply() {
        guard document.selectedSeries == series else { return }
        try? document.setChannel(channel, customColor: customColor, min: min, max: max, gamma: gamma,
                                 coalescing: coalescing)
    }
}

/// Holds a card's drag throttle (at most one `setChannel` per display frame while dragging). A drag is one undo
/// step: the first edit opens a batch on the document (`beginBatch`) and `end()` closes it. Created non-isolated
/// (it is a `@State` initial value); used only on the main actor.
final class ChannelThrottle {
    private var sender: ThrottledSender<ChannelEdit>?
    /// The document with an open undo batch (from the first edit of a drag until `end()`).
    private var batchDocument: OpenDocument?

    init() {}

    /// `batch: false` for edits that have no end (the colour panel); they coalesce by `ChannelEdit.coalescing`.
    @MainActor
    func submit(_ edit: ChannelEdit, batch: Bool = true) {
        if batch, batchDocument == nil {
            edit.document.beginBatch()
            batchDocument = edit.document
        }
        if sender == nil { sender = ThrottledSender<ChannelEdit> { $0.apply() } }
        sender?.submit(edit)
    }

    /// The drag ended: deliver the held value, then close the undo batch.
    @MainActor
    func end() {
        sender?.end()
        batchDocument?.endBatch()
        batchDocument = nil
    }
}

/// View ▸ Palette and the colour menu's palette items: recolour the visible channels of the shown series.
struct PaletteButtons: View {
    let document: OpenDocument
    /// Passed in: the menu bar has no `\.l10n` environment.
    let l10n: L10n

    var body: some View {
        Button(AppCommands.title(CommandID.publicationSafePalette, l10n)) { document.applyPalette(.publicationSafe) }
            .help(l10n["Colour-blind safe: magenta, green, cyan, yellow"])
        Button(AppCommands.title(CommandID.rgbPalette, l10n)) { document.applyPalette(.rgb) }
        Button(AppCommands.title(CommandID.greyPalette, l10n)) { document.applyPalette(.grey) }
    }
}

// MARK: - Histogram with range handles

/// The histogram with the min/max handles drawn on it: the excluded range is dimmed, handles drag (⌥ for ¼
/// speed), arrow keys step a focused handle (±1, ⇧ ±10), double-click resets a handle, and a value bubble
/// follows the handle while dragging.
struct HistogramRangeView: View {
    let bins: [Int]?
    let color: Color
    let minValue: Int
    let maxValue: Int
    /// Largest sample value of the channel's bit depth.
    let topValue: Int
    let channelName: String
    /// Clipping overlay on: the excluded ranges are tinted blue (below min) and red (above max), as on the canvas.
    var clippingTint = false
    /// A handle moved (live, throttled by the caller).
    let onChange: (_ min: Int?, _ max: Int?) -> Void
    let onEnd: () -> Void
    /// Immediate change (keyboard, double-click reset).
    let onReset: (_ min: Int?, _ max: Int?) -> Void

    private typealias Handle = RangeGeometry.Handle
    @State private var drag: (handle: Handle, start: Int, value: Int)?
    @FocusState private var focus: Handle?
    @Environment(\.l10n) private var l10n

    private static let barCount = 64
    private static let belowTint = Color(.sRGB, red: 64 / 255, green: 120 / 255, blue: 1, opacity: 0.42)
    private static let aboveTint = Color(.sRGB, red: 1, green: 64 / 255, blue: 48 / 255, opacity: 0.45)

    var body: some View {
        GeometryReader { geo in
            let width = max(geo.size.width - 8, 1)
            let lo = drag?.handle == .min ? drag!.value : minValue
            let hi = drag?.handle == .max ? drag!.value : maxValue
            let loX = 4 + RangeGeometry.x(for: lo, width: width, maxValue: topValue)
            let hiX = 4 + RangeGeometry.x(for: hi, width: width, maxValue: topValue)
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.08))
                bars(width: width, height: geo.size.height, loX: loX, hiX: hiX)
                // Dim the excluded ranges (tinted like the overlay while it is on).
                Rectangle().fill(clippingTint ? Self.belowTint : Color.black.opacity(0.35)).frame(width: max(loX, 0))
                Rectangle().fill(clippingTint ? Self.aboveTint : Color.black.opacity(0.35))
                    .frame(width: max(geo.size.width - hiX, 0))
                    .offset(x: hiX)
                handle(.min, x: loX, height: geo.size.height, value: lo)
                handle(.max, x: hiX, height: geo.size.height, value: hi)
            }
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .overlay(alignment: .topLeading) {
                if let drag {
                    ValueBubble(text: String(drag.value))
                        .position(x: min(max(drag.handle == .min ? loX : hiX, 16), geo.size.width - 16), y: -12)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .gesture(dragGesture(width: width, loX: loX, hiX: hiX))
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(l10n.format("%@ histogram", channelName))
    }

    private func bars(width: CGFloat, height: CGFloat, loX: CGFloat, hiX: CGFloat) -> some View {
        Canvas { context, size in
            guard let bins, !bins.isEmpty else { return }
            let heights = RangeGeometry.bars(bins, count: Self.barCount)
            let step = width / CGFloat(Self.barCount)
            for (i, h) in heights.enumerated() where h > 0 {
                let x = 4 + CGFloat(i) * step
                let barHeight = max(1, h * (size.height - 6))
                let rect = CGRect(x: x, y: size.height - barHeight, width: max(step - 1, 0.5), height: barHeight)
                let inside = x + step / 2 >= loX && x + step / 2 <= hiX
                context.fill(Path(rect), with: .color(color.opacity(inside ? 0.85 : 0.28)))
            }
        }
        .allowsHitTesting(false)
    }

    private func handle(_ which: Handle, x: CGFloat, height: CGFloat, value: Int) -> some View {
        let focused = focus == which
        return ZStack {
            Rectangle().fill(.white).frame(width: 2, height: height)
                .shadow(color: .black.opacity(0.6), radius: 0.5)
            RoundedRectangle(cornerRadius: 3).fill(.white).frame(width: 10, height: 18)
                .shadow(color: .black.opacity(0.5), radius: 1.5, y: 1)
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.accentColor, lineWidth: focused ? 2 : 0)
                    .frame(width: 14, height: 22))
        }
        .frame(width: 14, height: height)
        .position(x: x, y: height / 2)
        .focusable()
        .focusEffectDisabled()
        .focused($focus, equals: which)
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
            let up = press.key == .rightArrow || press.key == .upArrow
            step(which, current: value, up: up, large: press.modifiers.contains(.shift))
            return .handled
        }
        .accessibilityElement()
        .accessibilityLabel(which == .min ? l10n.format("%@ minimum", channelName) : l10n.format("%@ maximum", channelName))
        .accessibilityValue(String(value))
        .accessibilityAdjustableAction { direction in
            step(which, current: value, up: direction == .increment, large: false)
        }
        .help(which == .min ? l10n["Minimum: drag, or use the arrow keys (⇧ for ×10, ⌥-drag for fine control). Double-click resets."]
                            : l10n["Maximum: drag, or use the arrow keys (⇧ for ×10, ⌥-drag for fine control). Double-click resets."])
    }

    private func step(_ which: Handle, current: Int, up: Bool, large: Bool) {
        let range = which == .min ? 0...max(maxValue - 1, 0) : min(minValue + 1, topValue)...topValue
        let next = ValueStep.step(current, by: up ? 1 : -1, large: large, in: range)
        if which == .min { onReset(next, nil) } else { onReset(nil, next) }
    }

    private func dragGesture(width: CGFloat, loX: CGFloat, hiX: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { g in
                let fine = NSEvent.modifierFlags.contains(.option)
                if drag == nil {
                    let which = RangeGeometry.nearestHandle(toX: g.startLocation.x, minX: loX, maxX: hiX)
                    let handleX = which == .min ? loX : hiX
                    // A click away from the handles moves the nearer one there; a click on a handle grabs it.
                    let start = abs(g.startLocation.x - handleX) > 8
                        ? RangeGeometry.value(atX: g.startLocation.x - 4, width: width, maxValue: topValue)
                        : (which == .min ? minValue : maxValue)
                    drag = (which, start, start)
                    focus = which
                }
                guard let d = drag else { return }
                var v = RangeGeometry.dragged(from: d.start, translation: g.translation.width, width: width,
                                              maxValue: topValue, fine: fine)
                if d.handle == .min { v = min(v, max(maxValue - 1, 0)) } else { v = max(v, min(minValue + 1, topValue)) }
                if v != d.value || d.value == d.start {
                    drag = (d.handle, d.start, v)
                    if d.handle == .min { onChange(v, nil) } else { onChange(nil, v) }
                }
            }
            .onEnded { g in
                let d = drag
                drag = nil
                onEnd()
                // Double-click on a handle resets it (min → 0, max → the bit depth's top).
                if let d, abs(g.translation.width) < 2, (NSApp.currentEvent?.clickCount ?? 1) >= 2 {
                    if d.handle == .min { onReset(0, nil) } else { onReset(nil, topValue) }
                }
            }
    }
}

/// The live value shown above a handle or thumb while dragging.
struct ValueBubble: View {
    let text: String

    var body: some View {
        Text(verbatim: text)
            .font(.system(size: 10, weight: .medium).monospacedDigit())
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(Capsule().fill(Color(nsColor: .controlAccentColor)))
            .foregroundStyle(.white)
            .fixedSize()
    }
}

// MARK: - Gamma slider

/// Log-scaled gamma slider (0.1…5) with a detent at 1.0 and a tick there: ⌥-drag for ¼ speed, arrows
/// ±0.01 (⇧ ±0.1) when focused, double-click resets to 1, value bubble while dragging.
struct GammaSlider: View {
    let gamma: Float
    let label: String
    let onChange: (Float) -> Void
    let onEnd: () -> Void
    @State private var drag: (start: Double, value: Float)?
    @FocusState private var focused: Bool

    var body: some View {
        GeometryReader { geo in
            let width = max(geo.size.width - 14, 1)
            let shown = drag?.value ?? gamma
            let x = 7 + GammaScale.position(for: shown) * width
            let tickX = 7 + GammaScale.neutralPosition * width
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.12)).frame(height: 4)
                    .padding(.horizontal, 7)
                Rectangle().fill(Color.secondary).frame(width: 1, height: 12)
                    .position(x: tickX, y: geo.size.height / 2)
                Circle().fill(.white)
                    .shadow(color: .black.opacity(0.4), radius: 1.5, y: 1)
                    .overlay(Circle().strokeBorder(Color.black.opacity(0.25), lineWidth: 0.5))
                    .overlay(Circle().strokeBorder(Color.accentColor, lineWidth: focused ? 2 : 0).padding(-2))
                    .frame(width: 14, height: 14)
                    .position(x: x, y: geo.size.height / 2)
                if drag != nil {
                    ValueBubble(text: String(format: "%.2f", shown))
                        .position(x: min(max(x, 16), geo.size.width - 16), y: -10)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { g in
                    let fine = NSEvent.modifierFlags.contains(.option)
                    if drag == nil {
                        let thumb = 7 + GammaScale.position(for: gamma) * width
                        let start = abs(g.startLocation.x - thumb) > 8
                            ? Double((g.startLocation.x - 7) / width) : GammaScale.position(for: gamma)
                        drag = (start, GammaScale.gamma(at: start))
                        focused = true
                    }
                    guard let d = drag else { return }
                    let p = d.start + Double(g.translation.width / width) * (fine ? Double(RangeGeometry.fineFactor) : 1)
                    let value = GammaScale.gamma(at: p)
                    if value != d.value || abs(g.translation.width) < 0.5 {
                        drag = (d.start, value)
                        onChange(value)
                    }
                }
                .onEnded { g in
                    drag = nil
                    onEnd()
                    if abs(g.translation.width) < 2, (NSApp.currentEvent?.clickCount ?? 1) >= 2 { onChange(1); onEnd() }
                })
        }
        .frame(height: 20)
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
            let up = press.key == .rightArrow || press.key == .upArrow
            onChange(ValueStep.stepGamma(gamma, by: up ? 1 : -1, large: press.modifiers.contains(.shift)))
            onEnd()
            return .handled
        }
        .accessibilityElement()
        .accessibilityLabel(label)
        .accessibilityValue(String(format: "%.2f", gamma))
        .accessibilityAdjustableAction { direction in
            onChange(ValueStep.stepGamma(gamma, by: direction == .increment ? 1 : -1, large: false))
            onEnd()
        }
    }
}

// MARK: - Numeric fields

/// An integer field that commits on Return or when focus leaves, and steps with ↑/↓ (⇧ ×10).
/// (←/→ keep moving the insertion point, as in every Mac text field.)
struct IntField: View {
    let value: Int
    let range: ClosedRange<Int>
    let label: String
    let commit: (Int) -> Void
    @Environment(\.l10n) private var l10n

    var body: some View {
        TextField(label, value: Binding(get: { value }, set: { commit(min(max($0, range.lowerBound), range.upperBound)) }),
                  format: .number.grouping(.never).locale(l10n.locale))
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 11).monospacedDigit())
            .multilineTextAlignment(.trailing)
            .frame(width: 52)
            .controlSize(.small)
            .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                commit(ValueStep.step(value, by: press.key == .upArrow ? 1 : -1, large: press.modifiers.contains(.shift),
                                      in: range))
                return .handled
            }
            .help(l10n["↑/↓ step by 1, ⇧ by 10"])
            .accessibilityLabel(label)
    }
}

/// The gamma field (two decimals, locale decimal separator), ↑/↓ ±0.01 (⇧ ±0.1).
struct GammaField: View {
    let value: Float
    let label: String
    let commit: (Float) -> Void
    @Environment(\.l10n) private var l10n

    var body: some View {
        TextField(label, value: Binding(get: { Double(value) }, set: { commit(Float($0)) }),
                  format: .number.precision(.fractionLength(2)).grouping(.never).locale(l10n.locale))
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 11).monospacedDigit())
            .multilineTextAlignment(.trailing)
            .frame(width: 52)
            .controlSize(.small)
            .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                commit(ValueStep.stepGamma(value, by: press.key == .upArrow ? 1 : -1,
                                           large: press.modifiers.contains(.shift)))
                return .handled
            }
            .help(l10n["↑/↓ step by 0.01, ⇧ by 0.1"])
            .accessibilityLabel(label)
    }
}

// MARK: - Clipboard and colour panel

/// Copy Settings / Paste Settings: the channel's settings as JSON under a private pasteboard type (also as
/// text, so they can be read elsewhere). Paste accepts only the private type. Whether Paste is enabled is
/// decided from the pasteboard's types alone and cached per `changeCount`, so building a menu never reads or
/// decodes pasteboard data; decoding happens only when Paste is chosen.
@MainActor
enum ChannelClipboard {
    static let type = NSPasteboard.PasteboardType("app.odak.channel-settings")
    private static var checkedChangeCount = -1
    private static var available = false

    static func copy(_ settings: ChannelSettings) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setData(data, forType: type)
        pasteboard.setString(String(decoding: data, as: UTF8.self), forType: .string)
    }

    static func paste() -> ChannelSettings? {
        guard let data = NSPasteboard.general.data(forType: type) else { return nil }
        return try? JSONDecoder().decode(ChannelSettings.self, from: data)
    }

    static var hasSettings: Bool {
        let pasteboard = NSPasteboard.general
        if pasteboard.changeCount != checkedChangeCount {
            checkedChangeCount = pasteboard.changeCount
            available = pasteboard.availableType(from: [type]) != nil
        }
        return available
    }
}

/// Routes the shared colour panel to the card that opened it ("Custom…"). The route is dropped when that
/// card disappears or its document closes, so a later colour change can never reach a stale card.
@MainActor
final class ColourPanelBridge: NSObject {
    static let shared = ColourPanelBridge()
    private var onChange: ((NSColor) -> Void)?
    private var owner: UUID?
    private var document: ObjectIdentifier?

    func open(owner: UUID, document: OpenDocument, initial: NSColor, onChange: @escaping (NSColor) -> Void) {
        self.onChange = nil
        let panel = NSColorPanel.shared
        panel.showsAlpha = false
        panel.isContinuous = true
        panel.color = initial
        self.onChange = onChange
        self.owner = owner
        self.document = ObjectIdentifier(document)
        panel.setTarget(self)
        panel.setAction(#selector(colourChanged(_:)))
        panel.makeKeyAndOrderFront(nil)
    }

    /// The card `owner` went away.
    func release(owner: UUID) {
        if self.owner == owner { detach() }
    }

    /// `document` closed.
    func release(document: OpenDocument) {
        if self.document == ObjectIdentifier(document) { detach() }
    }

    var isRouted: Bool { onChange != nil }

    private func detach() {
        onChange = nil
        owner = nil
        document = nil
        let panel = NSColorPanel.shared
        panel.setTarget(nil)
        panel.setAction(nil)
    }

    @objc private func colourChanged(_ sender: NSColorPanel) {
        onChange?(sender.color)
    }
}
