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

/// The Z slider (Main board, "Z bar"): a 4-point track filled in the accent colour from the start to the thumb,
/// 1-point tick marks at the slices (every tenth of the range for deep stacks), a round white 16-point thumb.
/// Click or drag anywhere to jump; the value snaps to slices. With keyboard focus ←/→ (↓/↑) step one slice,
/// ⇧ or ⌥ with an arrow a tenth of the stack, Home/End go to the first/last slice. VoiceOver sees a slider (an
/// accessibility representation) whose value is "Slice N of M". Only `onChange` reaches the model, so rendering stays latest-wins.
struct ZSlider: View {
    let value: Int
    let depth: Int
    let label: String
    var onChange: (Int) -> Void
    @Environment(\.l10n) private var l10n
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.controlActiveState) private var activeState
    @Environment(\.colorScheme) private var colorScheme

    /// Up to this many slices get one tick each; deeper stacks get 11 evenly spaced ticks.
    static let maxTicksPerSlice = 40
    static let thumbSize: CGFloat = 16
    static let trackHeight: CGFloat = 4
    static let tickHeight: CGFloat = 8

    /// The highest slice index (at least 1, so a range always exists).
    private var top: Int { max(depth - 1, 1) }

    /// Tick positions as fractions of the track (0…1).
    static func tickFractions(depth: Int) -> [Double] {
        let top = max(depth - 1, 1)
        if depth <= maxTicksPerSlice { return (0..<max(depth, 2)).map { Double($0) / Double(top) } }
        return (0...10).map { Double($0) / 10 }
    }

    /// The slice under `x` on a slider `width` points wide (the thumb's centre travels between the two ends).
    static func slice(at x: CGFloat, width: CGFloat, depth: Int) -> Int {
        let top = max(depth - 1, 1)
        let usable = max(width - thumbSize, 1)
        let fraction = min(max((x - thumbSize / 2) / usable, 0), 1)
        return min(Int((fraction * CGFloat(top)).rounded()), max(depth - 1, 0))
    }

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let usable = max(width - Self.thumbSize, 1)
            let fraction = CGFloat(min(max(value, 0), top)) / CGFloat(top)
            let thumbX = Self.thumbSize / 2 + usable * fraction
            let midY = geometry.size.height / 2
            ZStack(alignment: .topLeading) {
                Capsule()
                    .fill(trackColour)
                    .frame(width: usable, height: Self.trackHeight)
                    .position(x: width / 2, y: midY)
                Capsule()
                    .fill(fillColour)
                    .frame(width: max(thumbX - Self.thumbSize / 2, 0), height: Self.trackHeight)
                    .position(x: Self.thumbSize / 2 + (thumbX - Self.thumbSize / 2) / 2, y: midY)
                ForEach(Array(Self.tickFractions(depth: depth).enumerated()), id: \.offset) { _, f in
                    Rectangle()
                        .fill(Color.secondary.opacity(0.8))
                        .frame(width: 1, height: Self.tickHeight)
                        .position(x: Self.thumbSize / 2 + usable * CGFloat(f), y: midY)
                }
                Circle()
                    .fill(Color.white)
                    .overlay(Circle().strokeBorder(Color.black.opacity(0.12), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.3), radius: 1.5, y: 0.5)
                    .frame(width: Self.thumbSize, height: Self.thumbSize)
                    .position(x: thumbX, y: midY)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                let slice = Self.slice(at: drag.location.x, width: width, depth: depth)
                if slice != value { onChange(slice) }
            })
        }
        .frame(height: 28)
        .focusable()
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow, .home, .end]) { press in
            step(press) ? .handled : .ignored
        }
        // VoiceOver sees a real slider (role, increment/decrement), named and valued as the UI says.
        .accessibilityRepresentation {
            Slider(value: Binding(get: { Double(value) }, set: { move(to: Int($0.rounded())) }),
                   in: 0...Double(top), step: 1)
                .accessibilityLabel(label)
                .accessibilityValue(l10n.format("Slice %lld of %lld", value + 1, depth))
        }
    }

    private var active: Bool { isEnabled && activeState != .inactive }

    private var trackColour: Color {
        colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.1)
    }

    private var fillColour: Color {
        active ? Color.accentColor : Color.secondary.opacity(0.5)
    }

    private func move(to target: Int) {
        let clamped = min(max(target, 0), max(depth - 1, 0))
        if clamped != value { onChange(clamped) }
    }

    private func step(_ press: KeyPress) -> Bool {
        let big = press.modifiers.contains(.shift) || press.modifiers.contains(.option)
        let stride = big ? max(1, depth / 10) : 1
        switch press.key {
        case .leftArrow, .downArrow: move(to: value - stride)
        case .rightArrow, .upArrow: move(to: value + stride)
        case .home: move(to: 0)
        case .end: move(to: depth - 1)
        default: return false
        }
        return true
    }
}
