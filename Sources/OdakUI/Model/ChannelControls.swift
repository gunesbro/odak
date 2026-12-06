import Foundation
import CoreGraphics

/// The gamma slider's log scale: position 0…1 maps to gamma 0.1…5 as `0.1 · 50^p`, with a detent that snaps
/// values within ±0.04 of 1.0 to exactly 1.0. Pure (tested).
public enum GammaScale {
    public static let minimum: Float = 0.1
    public static let maximum: Float = 5
    public static let neutral: Float = 1
    /// Half-width of the detent around 1.0.
    public static let detent: Float = 0.04
    private static let lowD = 0.1, highD = 5.0

    /// Slider position (0…1) of `gamma`, clamped.
    public static func position(for gamma: Float) -> Double {
        let g = Double(min(max(gamma.isFinite ? gamma : neutral, minimum), maximum))
        return min(max(log(g / lowD) / log(highD / lowD), 0), 1)
    }

    /// Gamma at slider position `p` (clamped to 0…1), snapped to the detent and rounded to 0.01.
    public static func gamma(at p: Double) -> Float {
        let t = min(max(p.isFinite ? p : 0, 0), 1)
        let g = lowD * pow(highD / lowD, t)
        return snapped(Float((g * 100).rounded() / 100))
    }

    /// 1.0 when `gamma` is within the detent, otherwise `gamma` clamped to 0.1…5.
    public static func snapped(_ gamma: Float) -> Float {
        // A small tolerance so 0.96 and 1.04 (not exact in binary) are inside.
        if abs(gamma - neutral) <= detent + 1e-5 { return neutral }
        return min(max(gamma, minimum), maximum)
    }

    /// Where the detent tick sits on the track (≈ 0.589).
    public static var neutralPosition: Double { position(for: neutral) }
}

/// Keyboard steps for the range handles and the numeric fields: ±1, or ±10 with ⇧ (gamma: ±0.01 / ±0.1).
public enum ValueStep {
    public static func step(_ value: Int, by direction: Int, large: Bool, in range: ClosedRange<Int>) -> Int {
        let next = value + direction.signum() * (large ? 10 : 1)
        return min(max(next, range.lowerBound), range.upperBound)
    }

    public static func stepGamma(_ gamma: Float, by direction: Int, large: Bool) -> Float {
        let next = Double(gamma) + Double(direction.signum()) * (large ? 0.1 : 0.01)
        let rounded = Float((next * 100).rounded() / 100)
        return min(max(rounded, GammaScale.minimum), GammaScale.maximum)
    }
}

/// Histogram geometry: value ↔ x, drags (⌥ for ¼ speed) and which handle a click picks. Pure (tested).
public enum RangeGeometry {
    public enum Handle: Sendable, Equatable {
        case min, max
    }

    /// Fine-control factor while ⌥ is held.
    public static let fineFactor: CGFloat = 0.25

    public static func x(for value: Int, width: CGFloat, maxValue: Int) -> CGFloat {
        guard maxValue > 0, width > 0 else { return 0 }
        return CGFloat(min(max(value, 0), maxValue)) / CGFloat(maxValue) * width
    }

    public static func value(atX x: CGFloat, width: CGFloat, maxValue: Int) -> Int {
        guard width > 0 else { return 0 }
        return Int((min(max(x, 0), width) / width * CGFloat(maxValue)).rounded())
    }

    /// The value a handle has after dragging `translation` points from where it was (`start`).
    public static func dragged(from start: Int, translation: CGFloat, width: CGFloat, maxValue: Int,
                               fine: Bool) -> Int {
        guard width > 0 else { return start }
        let delta = translation * (fine ? fineFactor : 1) / width * CGFloat(maxValue)
        return min(max(Int((CGFloat(start) + delta).rounded()), 0), maxValue)
    }

    /// The handle nearer to `x`; between coincident handles, the side the click is on.
    public static func nearestHandle(toX x: CGFloat, minX: CGFloat, maxX: CGFloat) -> Handle {
        if minX == maxX { return x < minX ? .min : .max }
        return abs(x - minX) <= abs(x - maxX) ? .min : .max
    }

    /// Bar heights (0…1) for `count` bars from 256 bins: bins are summed per bar and log-scaled, so faint
    /// tails stay visible next to a tall background peak.
    public static func bars(_ bins: [Int], count: Int) -> [Double] {
        guard count > 0, !bins.isEmpty else { return [] }
        var sums = [Double](repeating: 0, count: count)
        for (i, n) in bins.enumerated() {
            sums[min(i * count / bins.count, count - 1)] += Double(n)
        }
        let logs = sums.map { log1p($0) }
        let top = logs.max() ?? 0
        guard top > 0 else { return sums.map { _ in 0 } }
        return logs.map { $0 / top }
    }
}

/// Limits a stream of values (a drag) to one delivery per `interval` seconds: the first value goes out at
/// once, later ones within the interval are held (newest wins) and delivered when it has passed, and the
/// value held when the drag ends is delivered by `flush`. Pure: the caller passes the time (tested with an
/// injected clock).
public struct FrameCoalescer<Value> {
    public enum Decision {
        /// Deliver this value now.
        case send(Value)
        /// Held; deliver with `flush` at this time (the caller schedules one wake-up).
        case deferUntil(Double)
    }

    public let interval: Double
    public private(set) var lastSent: Double?
    public private(set) var pending: Value?

    /// One display frame at 60 Hz.
    public init(interval: Double = 1.0 / 60) {
        self.interval = interval
    }

    /// Returns nil when a held value was replaced (a wake-up is already scheduled).
    public mutating func submit(_ value: Value, now: Double) -> Decision? {
        if let last = lastSent, now - last < interval {
            let alreadyScheduled = pending != nil
            pending = value
            return alreadyScheduled ? nil : .deferUntil(last + interval)
        }
        lastSent = now
        pending = nil
        return .send(value)
    }

    /// The held value, if any (it then counts as sent at `now`).
    public mutating func flush(now: Double) -> Value? {
        guard let value = pending else { return nil }
        pending = nil
        lastSent = now
        return value
    }

    /// Forgets timing and any held value (a new drag starts fresh).
    public mutating func reset() {
        lastSent = nil
        pending = nil
    }
}

/// Delivers drag values to `deliver` through a `FrameCoalescer`, scheduling one wake-up (a one-shot sleep,
/// never a repeating timer) when a value is held. `end()` delivers the last held value at once.
@MainActor
final class ThrottledSender<Value> {
    private var coalescer: FrameCoalescer<Value>
    private let clock: () -> Double
    private let deliver: (Value) -> Void
    private var wakeUp: Task<Void, Never>?

    init(interval: Double = 1.0 / 60, clock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
         deliver: @escaping (Value) -> Void) {
        coalescer = FrameCoalescer(interval: interval)
        self.clock = clock
        self.deliver = deliver
    }

    func submit(_ value: Value) {
        switch coalescer.submit(value, now: clock()) {
        case .send(let v)?:
            deliver(v)
        case .deferUntil(let time)?:
            let delay = max(0, time - clock())
            wakeUp?.cancel()
            wakeUp = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                if let v = self.coalescer.flush(now: self.clock()) { self.deliver(v) }
            }
        case nil:
            break
        }
    }

    /// The drag ended: deliver what is held, cancel the wake-up and start fresh next time.
    func end() {
        wakeUp?.cancel()
        wakeUp = nil
        if let v = coalescer.flush(now: clock()) { deliver(v) }
        coalescer.reset()
    }
}

/// Solo and "composite off" as one small, replaceable piece (Task 14 adds the real solo stack and undo):
/// isolating a channel remembers the visibility before it; isolating the same channel again, or turning
/// composite back on, restores it. Pure (tested).
public struct ChannelIsolation: Equatable, Sendable {
    /// The channel shown alone.
    public var channel: Int
    /// Visibility before the first isolation.
    public var saved: [Bool]

    /// Solo `c`: show it alone, or restore when it is already the solo channel.
    public static func solo(_ c: Int, current: [Bool], state: ChannelIsolation?)
        -> (visibility: [Bool], state: ChannelIsolation?) {
        if let state, state.channel == c { return (restore(state, count: current.count), nil) }
        let saved = state?.saved ?? current
        return (current.indices.map { $0 == c }, ChannelIsolation(channel: c, saved: saved))
    }

    /// Composite off: the first visible channel (else channel 0) alone. Composite on: restore.
    public static func setComposite(_ on: Bool, current: [Bool], state: ChannelIsolation?)
        -> (visibility: [Bool], state: ChannelIsolation?) {
        if on {
            guard let state else { return (current, nil) }
            return (restore(state, count: current.count), nil)
        }
        if state != nil { return (current, state) }
        let first = current.firstIndex(of: true) ?? 0
        return solo(first, current: current, state: nil)
    }

    /// Hide every channel but `c` (not remembered).
    public static func hideOthers(_ c: Int, current: [Bool]) -> [Bool] {
        current.indices.map { $0 == c }
    }

    private static func restore(_ state: ChannelIsolation, count: Int) -> [Bool] {
        state.saved.count == count ? state.saved : Array(repeating: true, count: count)
    }
}
