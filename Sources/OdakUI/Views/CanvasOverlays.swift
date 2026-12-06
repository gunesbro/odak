import SwiftUI
import LIFRender

/// Dark translucent chrome used by every overlay on the (always black) canvas, in both appearances.
private struct CanvasChrome: ViewModifier {
    var cornerRadius: CGFloat = 7

    func body(content: Content) -> some View {
        content
            .foregroundStyle(Color(white: 0.9))
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .background(Color(white: 0.12).opacity(0.78),
                        in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .environment(\.colorScheme, .dark)
    }
}

extension View {
    func canvasChrome(cornerRadius: CGFloat = 7) -> some View { modifier(CanvasChrome(cornerRadius: cornerRadius)) }
}

/// Top-right zoom control: − · 75% · + | Fit ⌘0.
struct ZoomCapsule: View {
    @ObservedObject var viewport: ViewportModel
    @Environment(\.l10n) private var l10n

    var body: some View {
        HStack(spacing: 0) {
            Button { viewport.zoomOut() } label: {
                Image(systemName: "minus").frame(width: 26, height: 28).contentShape(Rectangle())
            }
            .help(l10n["Zoom Out (⌘−)"])
            .accessibilityLabel(l10n["Zoom Out"])
            Text(ViewerFormat.zoomPercent(Double(viewport.transform.scale), locale: l10n.locale))
                .font(.system(size: 11).monospacedDigit())
                .frame(minWidth: 44)
                .accessibilityLabel(l10n["Zoom"])
            Button { viewport.zoomIn() } label: {
                Image(systemName: "plus").frame(width: 26, height: 28).contentShape(Rectangle())
            }
            .help(l10n["Zoom In (⌘+)"])
            .accessibilityLabel(l10n["Zoom In"])
            Rectangle().fill(.white.opacity(0.18)).frame(width: 1, height: 16).padding(.horizontal, 3)
            Button { viewport.zoomToFit() } label: {
                HStack(spacing: 5) {
                    Text(l10n["Fit"]).font(.system(size: 11, weight: .medium))
                    KeyCap("⌘0")
                }
                .padding(.horizontal, 8)
                .frame(height: 28)
                .contentShape(Rectangle())
            }
            .help(l10n["Zoom to Fit (⌘0)"])
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 2)
        .frame(height: 28)
        .canvasChrome()
    }
}

/// A small keyboard shortcut cap, as in the design (`.kbd`).
struct KeyCap: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(verbatim: text)
            .font(.system(size: 10).monospaced())
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.secondary.opacity(0.45), lineWidth: 1))
    }
}

/// Bottom-right scale bar, sized to about 1/8 of the visible width (1-2-5 lengths) and scaled with zoom.
struct ScaleBarOverlay: View {
    /// Image pixel size in µm.
    let pixelSizeMicrons: Double
    @ObservedObject var viewport: ViewportModel
    @Environment(\.l10n) private var l10n

    var body: some View {
        if let bar = Self.bar(pixelSizeMicrons: pixelSizeMicrons, scale: Double(viewport.transform.scale),
                              viewWidth: Double(viewport.viewSize.width)) {
            VStack(spacing: 5) {
                Rectangle()
                    .fill(.white)
                    .frame(width: bar.points, height: 4)
                    .overlay(Rectangle().strokeBorder(.black.opacity(0.9), lineWidth: 0.5).padding(-1))
                Text(ViewerFormat.scaleBarLabel(bar.microns, locale: l10n.locale))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .shadow(color: .black, radius: 2)
                    .shadow(color: .black, radius: 3)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(l10n.format("Scale bar: %@", ViewerFormat.scaleBarLabel(bar.microns, locale: l10n.locale)))
        }
    }

    /// Bar length in µm and on-screen points, or nil without a usable pixel size.
    static func bar(pixelSizeMicrons: Double, scale: Double, viewWidth: Double) -> (microns: Double, points: Double)? {
        guard pixelSizeMicrons > 0, pixelSizeMicrons.isFinite, scale > 0, viewWidth > 0 else { return nil }
        let visibleMicrons = viewWidth / scale * pixelSizeMicrons
        let microns = ScaleBar.niceLengthMicrons(imageWidthMicrons: visibleMicrons)
        let points = microns / pixelSizeMicrons * scale
        guard points.isFinite, points >= 1 else { return nil }
        return (microns, points)
    }
}

/// Bottom-left readout: x 512 y 388 | ■ 142 ■ 61 ■ 9.
struct PixelReadoutView: View {
    let readout: PixelReadout
    @Environment(\.l10n) private var l10n

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                Text(verbatim: "x").foregroundStyle(Color(white: 0.7))
                Text(verbatim: "\(readout.x)")
                Text(verbatim: "y").foregroundStyle(Color(white: 0.7))
                Text(verbatim: "\(readout.y)")
            }
            Rectangle().fill(.white.opacity(0.18)).frame(width: 1, height: 14)
            ForEach(Array(readout.values.enumerated()), id: \.offset) { index, value in
                HStack(spacing: 5) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Color(rgb: index < readout.colors.count ? readout.colors[index] : SIMD3(1, 1, 1)))
                        .frame(width: 8, height: 8)
                    Text(verbatim: "\(value)")
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(l10n.format("Channel %lld: %lld", index + 1, value))
            }
        }
        .font(.system(size: 11).monospaced())
        .padding(.horizontal, 10)
        .frame(height: 26)
        .canvasChrome()
    }
}

/// A small non-modal status capsule at the top centre of the canvas.
struct StatusPill: View {
    let text: String
    var detail: String? = nil
    var showsProgress = true

    var body: some View {
        HStack(spacing: 8) {
            if showsProgress { ProgressView().controlSize(.small) }
            Text(text).font(.system(size: 12))
            if let detail {
                Text(verbatim: "· " + detail).font(.system(size: 11)).foregroundStyle(Color(white: 0.7))
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 28)
        .canvasChrome(cornerRadius: 14)
        .accessibilityElement(children: .combine)
    }
}

extension Color {
    init(rgb: SIMD3<Float>) {
        self.init(.sRGB, red: Double(rgb.x), green: Double(rgb.y), blue: Double(rgb.z), opacity: 1)
    }
}
