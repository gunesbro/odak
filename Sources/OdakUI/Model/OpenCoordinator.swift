import Foundation
import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Routes "open this file" requests (⌘O, Open Recent, drops on a window or the Dock icon, Finder) to windows.
///
/// One window per file (HIG for document-style apps; system window tabbing merges them on request):
/// - a file that is already open brings its window forward;
/// - an empty key window takes the file;
/// - otherwise a new window opens. Requests that arrive before any window exists (launch by dropping on the
///   Dock icon) wait until the first window appears and claims them.
@MainActor
public final class OpenCoordinator: ObservableObject {
    public static let shared = OpenCoordinator()

    /// The `.lif` content type (dynamic until the app bundle declares it in Task 13).
    public nonisolated static let lifType = UTType(filenameExtension: "lif") ?? .data

    /// Captured from a window's environment; opens a new window for a URL value.
    var openWindow: OpenWindowAction?
    private var pending: [URL] = []
    /// Windows without a file, keyed by window id, with the closure that loads a file into them.
    private var emptyWindows: [UUID: (URL) -> Void] = [:]
    private var keyWindow: UUID?
    /// Files shown by open windows.
    private var openFiles: [UUID: URL] = [:]

    public init() {}

    public nonisolated static func isLIF(_ url: URL) -> Bool {
        url.isFileURL && url.pathExtension.lowercased() == "lif"
    }

    /// Opens every `.lif` in `urls`; others are ignored. `preferring` names the window the request came from
    /// (a drop target or the key window).
    public func open(_ urls: [URL], preferring window: UUID? = nil) {
        for url in urls where Self.isLIF(url) { route(url.standardizedFileURL, preferring: window) }
    }

    /// Shows the standard Open panel filtered to `.lif`.
    public func showOpenPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [Self.lifType]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        let window = NSApp.keyWindow
        Task { @MainActor [weak self] in
            let response: NSApplication.ModalResponse
            if let window {
                response = await panel.beginSheetModal(for: window)
            } else {
                response = await panel.begin()
            }
            guard response == .OK else { return }
            self?.open(panel.urls)
        }
    }

    // MARK: Window registration

    func windowAppeared(_ id: UUID, openWindow: OpenWindowAction) {
        self.openWindow = openWindow
    }

    /// The menu bar's `openWindow` (`OdakCommands`), available before any window exists. Used only by
    /// `openNewWindow(for:)`, so a document an agent opened while no window is open still gets one; ordinary
    /// requests at launch keep waiting for the first window (no extra window next to the launch window).
    private var menuOpenWindow: OpenWindowAction?

    /// Returns whether the action was taken (the first one is kept).
    @discardableResult
    public func captureOpenWindow(_ action: OpenWindowAction) -> Bool {
        guard menuOpenWindow == nil else { return false }
        menuOpenWindow = action
        return true
    }

    /// Opens a new window for `url` (an agent-opened document no window claimed): withdraws it from the
    /// waiting requests and asks SwiftUI for a window presenting it. Without an `openWindow` action yet the
    /// request waits for the first window, which claims it.
    public func openNewWindow(for url: URL) {
        let url = url.standardizedFileURL
        guard let openWindow = openWindow ?? menuOpenWindow else {
            if !pending.contains(url) { pending.append(url) }
            return
        }
        pending.removeAll { $0 == url }
        openWindow(value: url)
    }

    /// A window without a file registers how to load one; it immediately takes a waiting request.
    func registerEmpty(_ id: UUID, load: @escaping (URL) -> Void) {
        openFiles[id] = nil
        if !pending.isEmpty {
            let url = pending.removeFirst()
            load(url)
            let rest = pending
            pending = []
            open(rest)
            return
        }
        emptyWindows[id] = load
    }

    func registerFile(_ id: UUID, url: URL) {
        emptyWindows[id] = nil
        openFiles[id] = url.standardizedFileURL
    }

    func windowClosed(_ id: UUID) {
        emptyWindows[id] = nil
        openFiles[id] = nil
        if keyWindow == id { keyWindow = nil }
    }

    func windowBecameKey(_ id: UUID) {
        keyWindow = id
    }

    private func route(_ url: URL, preferring window: UUID?) {
        if openFiles.values.contains(url), let openWindow {
            openWindow(value: url)   // SwiftUI brings the window presenting this value to the front
            return
        }
        for candidate in [window, keyWindow].compactMap({ $0 }) {
            if let load = emptyWindows.removeValue(forKey: candidate) {
                load(url)
                return
            }
        }
        if let openWindow {
            openWindow(value: url)
        } else if let first = emptyWindows.first {
            emptyWindows[first.key] = nil
            first.value(url)
        } else {
            pending.append(url)
        }
    }
}
