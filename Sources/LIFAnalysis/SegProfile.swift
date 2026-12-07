// TEMPORARY profiling hooks (removed before the task is finished).
enum SegProfile {
    nonisolated(unsafe) static var enabled = false
    nonisolated(unsafe) static var log: [String] = []
    nonisolated(unsafe) static var last = ContinuousClock.now

    static func start() {
        log = []
        last = ContinuousClock.now
    }

    static func mark(_ name: String) {
        guard enabled else { return }
        let now = ContinuousClock.now
        let d = now - last
        let ms = Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
        log.append("\(name) \(Int(ms * 10) / 10)")
        last = now
    }
}
