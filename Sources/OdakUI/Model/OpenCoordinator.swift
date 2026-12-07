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
    ///
    /// Returns false, opening nothing, while a window requested for the same URL less than
    /// `windowArrivalTimeout` ago has not shown up yet (SwiftUI can take over a second): no duplicate window.
    @discardableResult
    public func openNewWindow(for url: URL) -> Bool {
        let url = url.standardizedFileURL
        if let requested = windowRequests[url], now().timeIntervalSince(requested) < windowArrivalTimeout {
            return false
        }
        guard let open = windowOpener else {
            if !pending.contains(url) { pending.append(url) }
            return true
        }
        pending.removeAll { $0 == url }
        open(url)
        return true
    }

    /// URLs a new window was requested for, until a window shows that file.
    private var windowRequests: [URL: Date] = [:]
    /// After this long a requested window counts as lost and may be requested again.
    var windowArrivalTimeout: TimeInterval = 5
    /// The clock (tests move it).
    var now: () -> Date = Date.init
    /// Replaces SwiftUI's `openWindow(value:)` (tests).
    var openOverride: ((URL) -> Void)?

    /// Opens a window for the URL (or brings forward the one showing it) and remembers the request.
    private var windowOpener: ((URL) -> Void)? {
        let action: ((URL) -> Void)?
        if let openOverride {
            action = openOverride
        } else if let openWindow = openWindow ?? menuOpenWindow {
            action = { openWindow(value: $0) }
        } else {
            action = nil
        }
        guard let action else { return nil }
        return { [weak self] url in
            self?.windowRequests[url] = self?.now()
            action(url)
        }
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
        windowRequests[url.standardizedFileURL] = nil
    }

    func windowClosed(_ id: UUID) {
        emptyWindows[id] = nil
        openFiles[id] = nil
        if keyWindow == id { keyWindow = nil }
    }

    func windowBecameKey(_ id: UUID) {
        keyWindow = id
    }

    /// Ordinary requests use only a window's own action (or the test override), never the menu bar's: at
    /// launch they wait for the first window instead of opening a second one.
    private var routeOpener: ((URL) -> Void)? {
        openWindow == nil && openOverride == nil ? nil : windowOpener
    }

    private func route(_ url: URL, preferring window: UUID?) {
        if openFiles.values.contains(url), let open = routeOpener {
            open(url)   // SwiftUI brings the window presenting this value to the front
            windowRequests[url] = nil   // nothing new is on its way
            return
        }
        for candidate in [window, keyWindow].compactMap({ $0 }) {
            if let load = emptyWindows.removeValue(forKey: candidate) {
                load(url)
                return
            }
        }
        if let open = routeOpener {
            open(url)
        } else if let first = emptyWindows.first {
            emptyWindows[first.key] = nil
            first.value(url)
        } else {
            pending.append(url)
        }
    }
}
