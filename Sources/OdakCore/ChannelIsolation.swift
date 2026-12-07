import Foundation

/// Solo and "composite off" as one small value (moved from OdakUI, Task 14): isolating a channel remembers the
/// visibility before it; isolating the same channel again, or turning composite back on, restores it. Pure
/// (tested). `OpenDocument` keeps one per series and applies the visibility through its settings choke point.
public struct ChannelIsolation: Equatable, Sendable {
    /// The channel shown alone.
    public var channel: Int
    /// Visibility before the first isolation.
    public var saved: [Bool]

    public init(channel: Int, saved: [Bool]) {
        self.channel = channel
        self.saved = saved
    }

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

    /// True while `visibility` is exactly "`channel` alone"; any other visibility means the isolation is stale.
    public func describes(_ visibility: [Bool]) -> Bool {
        visibility.indices.contains(channel) && visibility.indices.allSatisfy { visibility[$0] == ($0 == channel) }
    }

    static func restore(_ state: ChannelIsolation, count: Int) -> [Bool] {
        state.saved.count == count ? state.saved : Array(repeating: true, count: count)
    }
}
