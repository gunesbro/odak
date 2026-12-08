import Foundation

/// Test hook for the rule that nothing heavy runs on the main thread: file open, plane access, GPU upload and
/// render, projection, image encoding and export placement call `note`. Debug builds record the entry points
/// that ran on the main thread, so a test can prove the rule structurally instead of by timing; release
/// builds record nothing.
public enum HeavyWorkProbe {
    public static func note(_ entry: String) {
        #if DEBUG
        guard Thread.isMainThread else { return }
        recorder.append(entry)
        #endif
    }

    #if DEBUG
    /// Entry points seen on the main thread since the last call, in order (at most 100); clears the record.
    public static func drainMainThreadHits() -> [String] { recorder.drain() }

    private static let recorder = Recorder()

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var hits: [String] = []

        func append(_ entry: String) {
            lock.lock()
            if hits.count < 100 { hits.append(entry) }
            lock.unlock()
        }

        func drain() -> [String] {
            lock.lock()
            defer { lock.unlock() }
            let out = hits
            hits = []
            return out
        }
    }
    #else
    /// Release builds record nothing; this keeps test code compiling in release (speed-gate runs).
    public static func drainMainThreadHits() -> [String] { [] }
    #endif
}
