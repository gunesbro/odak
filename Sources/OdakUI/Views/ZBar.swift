import SwiftUI
import AppKit
import LIFKit
import OdakCore

/// The bottom Z bar: label, previous/next, a tick-marked slider over 0…depth−1, an editable 1-based slice
/// field, "/ 5 · z = 7.30 µm" and the step/size/bit-depth info. Hidden for single planes and in multi-select
/// (the caller decides). Dimmed in max projection, where the slice does not apply.
public struct ZBar: View {
    @ObservedObject var document: OpenDocument
    var onSetZ: (Int) -> Void
    @Environment(\.l10n) private var l10n

    public init(document: OpenDocument, onSetZ: @escaping (Int) -> Void) {
        self.document = document
        self.onSetZ = onSetZ
    }

    public var body: some View {
        let series = document.seriesInfo
        let depth = series.depth
        let z = document.z
        let projecting = document.projection == .max
        HStack(spacing: 12) {
            Text(l10n["Z slice"])
                .font(.system(size: 12, weight: .semibold))
                .lineLimit(1)
                .fixedSize()
            HStack(spacing: 12) {
                Button { onSetZ(z - 1) } label: {
                    Image(systemName: "chevron.left").frame(width: 22, height: 22).contentShape(Rectangle())
                }
                .disabled(z <= 0)
                .help(l10n["Previous slice (←)"])
                .accessibilityLabel(l10n["Previous Slice"])
                ZSlider(value: z, depth: depth, label: l10n["Z slice"], onChange: onSetZ)
                    .frame(minWidth: 120)
                Button { onSetZ(z + 1) } label: {
                    Image(systemName: "chevron.right").frame(width: 22, height: 22).contentShape(Rectangle())
                }
                .disabled(z >= depth - 1)
                .help(l10n["Next slice (→)"])
                .accessibilityLabel(l10n["Next Slice"])
                SliceField(value: z + 1, depth: depth, label: l10n["Z slice"]) { onSetZ($0 - 1) }
                HStack(spacing: 4) {
                    Text(verbatim: ViewerFormat.sliceTotal(depth: depth))
                    if let position = ViewerFormat.zPosition(index: z, stepMicrons: series.zStepMicrons.map(abs),
                                                             locale: l10n.locale) {
                        Text(verbatim: "·")
                        Text(position)
                    }
                }
                .font(.system(size: 12).monospacedDigit())
                .lineLimit(1)
                .fixedSize()
            }
            .buttonStyle(.borderless)
            .disabled(projecting)
            .opacity(projecting ? 0.5 : 1)
            Divider().frame(height: 20)
            Text(projecting ? l10n.format("Max projection of %lld slices", depth) : ViewerFormat.zInfo(series, l10n: l10n))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                // Laid out before the flexible slider, so the slider gives up width first and the divider is
                // never left without its text; the text only truncates once the slider is at its minimum.
                .layoutPriority(1)
        }
        .padding(.horizontal, 16)
        .frame(height: 48)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }
}

/// The 1-based slice number field; commits on Return or when focus leaves, clamped to 1…depth.
struct SliceField: View {
    let value: Int
    let depth: Int
    let label: String
    var onCommit: (Int) -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField(label, text: $text)
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .multilineTextAlignment(.trailing)
            .font(.system(size: 12).monospacedDigit())
            .frame(width: 44)
            .focused($focused)
            .onSubmit { commit() }
            .onChange(of: focused) { _, isFocused in
                if !isFocused { commit() }
            }
            .onChange(of: value, initial: true) { _, newValue in
                if !focused { text = "\(newValue)" }
            }
            .accessibilityLabel(label)
    }

    private func commit() {
        if let n = Int(text.trimmingCharacters(in: .whitespaces)) {
            let clamped = min(max(n, 1), depth)
            if clamped != value { onCommit(clamped) }
            text = "\(clamped)"
        } else {
            text = "\(value)"
        }
    }
}

/// `NSSlider` with tick marks at every slice (or every tenth of the range for deep stacks). Native control:
/// keyboard, VoiceOver and the system look come for free. AppKit draws no filled track on a slider with tick
/// marks, so `ZSliderCell` adds the accent fill up to the knob (Main board: the Z track is filled in the accent
/// colour).
struct ZSlider: NSViewRepresentable {
    let value: Int
    let depth: Int
    let label: String
    var onChange: (Int) -> Void

    /// Up to this many slices get one tick each; deeper stacks get 11 evenly spaced ticks.
    static let maxTicksPerSlice = 40

    func makeCoordinator() -> Coordinator { Coordinator(onChange: onChange) }

    func makeNSView(context: Context) -> NSSlider {
        let slider = ZSliderControl(value: Double(value), minValue: 0, maxValue: Double(max(depth - 1, 1)),
                                    target: context.coordinator, action: #selector(Coordinator.changed(_:)))
        slider.isContinuous = true
        slider.tickMarkPosition = .below
        configure(slider)
        return slider
    }

    func updateNSView(_ slider: NSSlider, context: Context) {
        context.coordinator.onChange = onChange
        configure(slider)
    }

    private func configure(_ slider: NSSlider) {
        let top = Double(max(depth - 1, 1))
        if slider.maxValue != top { slider.maxValue = top }
        let perSlice = depth <= Self.maxTicksPerSlice
        let ticks = perSlice ? depth : 11
        if slider.numberOfTickMarks != ticks { slider.numberOfTickMarks = ticks }
        slider.allowsTickMarkValuesOnly = perSlice
        if Int(slider.doubleValue.rounded()) != value { slider.doubleValue = Double(value) }
        slider.setAccessibilityLabel(label)
        slider.setAccessibilityValueDescription("\(value + 1) / \(depth)")
    }

    @MainActor
    final class Coordinator: NSObject {
        var onChange: (Int) -> Void

        init(onChange: @escaping (Int) -> Void) {
            self.onChange = onChange
        }

        @objc func changed(_ sender: NSSlider) {
            onChange(Int(sender.doubleValue.rounded()))
        }
    }
}

/// The Z slider's control: `ZSliderCell`, redrawn when its window or the app gains or loses focus (the fill is
/// accent-coloured only in the active window, as AppKit's own filled tracks are).
final class ZSliderControl: NSSlider {
    override class var cellClass: AnyClass? {
        get { ZSliderCell.self }
        set {}
    }

    private static let focusNotifications: [(Notification.Name, Bool)] = [
        (NSWindow.didBecomeKeyNotification, true), (NSWindow.didResignKeyNotification, true),
        (NSApplication.didBecomeActiveNotification, false), (NSApplication.didResignActiveNotification, false),
    ]

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        NotificationCenter.default.removeObserver(self)
        for (name, fromWindow) in Self.focusNotifications {
            if fromWindow, newWindow == nil { continue }
            NotificationCenter.default.addObserver(self, selector: #selector(focusChanged(_:)), name: name,
                                                   object: fromWindow ? newWindow : NSApp)
        }
    }

    @objc private func focusChanged(_ notification: Notification) {
        needsDisplay = true
    }
}

/// Draws the native bar and tick marks, then the filled part of the track (accent colour in the active window,
/// a neutral fill otherwise) from the start to the knob.
final class ZSliderCell: NSSliderCell {
    static let fillThickness: CGFloat = 4

    override func drawBar(inside rect: NSRect, flipped: Bool) {
        super.drawBar(inside: rect, flipped: flipped)
        guard maxValue > minValue else { return }
        let knob = knobRect(flipped: flipped)
        let t = Self.fillThickness
        let fill = NSRect(x: rect.minX, y: rect.midY - t / 2, width: max(0, knob.midX - rect.minX), height: t)
        guard fill.width > 0 else { return }
        let active = isEnabled && NSApp.isActive && (controlView?.window?.isKeyWindow ?? false)
        (active ? NSColor.controlAccentColor : NSColor.tertiaryLabelColor).setFill()
        NSBezierPath(roundedRect: fill, xRadius: t / 2, yRadius: t / 2).fill()
    }
}
