import Foundation

/// A short, non-modal message over the canvas ("Exported 3 files" with Show in Finder). It disappears by
/// itself after a few seconds (one one-shot sleep per toast, no repeating timer). Only the toast overlay
/// observes this object.
@MainActor
public final class ToastCenter: ObservableObject {
    public struct Toast: Equatable, Identifiable, Sendable {
        public let id = UUID()
        public let message: String
        /// Files to reveal with "Show in Finder" (none: no button).
        public let reveal: [URL]
    }

    @Published public private(set) var current: Toast?
    static let duration: Duration = .seconds(6)
    private var dismissal: Task<Void, Never>?

    public init() {}

    public func show(_ message: String, reveal: [URL] = []) {
        let toast = Toast(message: message, reveal: reveal)
        current = toast
        dismissal?.cancel()
        dismissal = Task { [weak self] in
            try? await Task.sleep(for: Self.duration)
            guard !Task.isCancelled, let self, self.current?.id == toast.id else { return }
            self.current = nil
        }
    }

    public func dismiss() {
        dismissal?.cancel()
        current = nil
    }
}
