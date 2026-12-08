import SwiftUI
import AppKit
import UniformTypeIdentifiers
import LIFKit
import LIFMCP
import OdakCore

/// A cell the results window asked the viewer to show (`WindowModel.revealCell`). The analysis overlay may
/// observe `ResultsCenter.revealedCell` to highlight it.
public struct RevealedCell: Equatable, Sendable {
    public let document: DocumentID
    public let series: Int
    /// Nil: the whole series (its summary row).
    public let cell: Int?
    /// The analysed slice, 0-based.
    public let z: Int
}

/// The app's one results window: its model, opening it, export, copying the methods text, revealing a row in its
/// viewer window. Owned here (not by the window's view) so the menu commands work while the window is closed.
@MainActor
public final class ResultsCenter: ObservableObject {
    /// The window scene's id (`Window(…, id:)` in the app).
    public static let windowID = "results"
    public static let shared = ResultsCenter(viewer: .shared)

    public let model: ResultsModel
    let viewer: ViewerState
    /// The last revealed cell (for the analysis overlay's highlight; observe `objectWillChange`).
    public var revealedCell: RevealedCell? { willSet { objectWillChange.send() } }
    /// The methods sheet last opened from the results window.
    public private(set) var methods: MethodsModel?
    /// A short note in the results window's status bar ("Saved 2 files"), cleared after a few seconds.
    public private(set) var notice: String? { willSet { objectWillChange.send() } }
    /// Where exports remember their folder.
    var exportStore: ExportSettingsStore = .shared
    /// Replaces SwiftUI's `openWindow(id:)` (tests).
    var openOverride: (() -> Void)?

    private var openWindowAction: OpenWindowAction?
    private var noticeTask: Task<Void, Never>?

    /// `follows`: the model reads `viewer`'s documents (false: tests feed it with `setSources`).
    init(viewer: ViewerState, follows: Bool = true) {
        self.viewer = viewer
        model = ResultsModel(viewer: follows ? viewer : nil)
    }

    /// The menu bar's `openWindow` (captured once, like `OpenCoordinator.captureOpenWindow`).
    @discardableResult
    public func captureOpenWindow(_ action: OpenWindowAction) -> Bool {
        guard openWindowAction == nil else { return false }
        openWindowAction = action
        return true
    }

    /// Opens the results window, or brings it forward (Show Results).
    public func showWindow() {
        model.rebuildNow()
        if let openOverride {
            openOverride()
            return
        }
        if let action = openWindowAction ?? OpenCoordinator.shared.openWindow {
            action(id: Self.windowID)
        }
    }

    func show(notice text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }

    // MARK: Reveal

    /// Shows `key`'s series on its analysed slice in its viewer window (opening one when none shows the document)
    /// and reveals the cell.
    static func reveal(_ key: ResultsSeriesKey, cell: Int?, in document: OpenDocument?) {
        guard let document, !document.isClosed else { return }
        if let window = AppUIBridge.shared.window(for: document.id) {
            window.revealCell(document: document.id, series: key.series, cell: cell)
        } else {
            if document.selectedSeries != key.series { try? document.selectSeries(key.series) }
            WindowModel.showAnalysedSlice(key.series, in: document)
            AppUIBridge.shared.openWindow(for: document)
        }
    }

    // MARK: Methods

    /// What the methods text describes: the analysis on screen in `window`; else the selected series of the
    /// results window; else every analysed series in its scope.
    public func methodsSubjects(window: WindowModel?) -> [MethodsSubject] {
        if let doc = window?.document, let a = doc.currentAnalysis {
            let step = doc.seriesInfo.zStepMicrons.map(abs)
            return [MethodsSubject(file: doc.file.url.lastPathComponent, analysis: a, zStepMicrons: step)]
        }
        return resultsMethodsSubjects()
    }

    /// The selected series of the results window, else every one in its scope.
    public func resultsMethodsSubjects() -> [MethodsSubject] {
        let selected = model.selectedSeries
        return (selected.isEmpty ? model.scopedSources : selected).map(MethodsSubject.init)
    }

    public func canCopyMethods(window: WindowModel?) -> Bool {
        window?.document?.currentAnalysis != nil || !model.sources.isEmpty
    }

    /// Copy Methods Text: the English paragraph and references of the analysis `methodsSubjects` picks.
    @discardableResult
    public func copyMethodsText(window: WindowModel?, language: MethodsModel.Language = .en) -> Bool {
        let subjects = methodsSubjects(window: window)
        guard !subjects.isEmpty else { return false }
        Self.copy(MethodsModel(subjects: subjects).fullText(language))
        return true
    }

    /// Opens the methods sheet on `parent` (the results window) for its selection (or scope).
    public func showMethodsSheet(parent: NSWindow? = nil) {
        let subjects = resultsMethodsSubjects()
        guard !subjects.isEmpty else { return }
        let methods = MethodsModel(subjects: subjects)
        self.methods = methods
        if let parent { MethodsSheetPresenter.present(methods, on: parent, l10n: Self.appL10n) }
    }

    static func copy(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    // MARK: Export

    public var canExport: Bool { !model.scopedSources.isEmpty }

    /// Export CSV…: a save panel (sheet on `parent`) with the option to save the per-spot table as a second file;
    /// writing runs off the main actor. `done` gets the files written (or nil on cancel or failure).
    public func exportCSV(l10n: L10n, parent: NSWindow?, done: (@MainActor @Sendable ([URL]?) -> Void)? = nil) {
        model.rebuildNow()
        let content = model.exportContent
        guard !content.items.isEmpty else {
            NSSound.beep()
            done?(nil)
            return
        }
        let store = exportStore
        let lifURL = model.singleFileURL ?? model.scopedSources.first?.fileURL
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = ResultsCSVExport.defaultName(fileURL: model.singleFileURL, l10n: l10n)
        panel.directoryURL = ResultsCSVExport.initialFolder(store: store, lifURL: lifURL)
        let check = NSButton(checkboxWithTitle: l10n["Also save the per-spot table as a second file"], target: nil,
                             action: nil)
        check.state = store.defaults.bool(forKey: ResultsCSVExport.spotsKey) ? .on : .off
        check.sizeToFit()
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: check.frame.width + 40, height: check.frame.height + 20))
        check.frame.origin = NSPoint(x: 20, y: 10)
        accessory.addSubview(check)
        panel.accessoryView = accessory
        Task { @MainActor [weak self] in
            let response: NSApplication.ModalResponse
            if let parent {
                response = await panel.beginSheetModal(for: parent)
            } else {
                response = await panel.begin()
            }
            guard response == .OK, let url = panel.url else {
                done?(nil)
                return
            }
            let spots = check.state == .on
            store.defaults.set(spots, forKey: ResultsCSVExport.spotsKey)
            store.defaults.set(url.deletingLastPathComponent().path, forKey: ResultsCSVExport.folderKey)
            let spotsURL = spots ? ResultsCSVExport.spotsURL(for: url) : nil
            let items = content.items, rows = content.rows
            let result = await Task.detached(priority: .userInitiated) {
                try ResultsCSVExport.write(items: items, rows: rows, to: url, spotsURL: spotsURL)
            }.result
            switch result {
            case .success(let urls):
                self?.show(notice: urls.count == 1 ? l10n["Saved 1 file"] : l10n.format("Saved %lld files", urls.count))
                done?(urls)
            case .failure(let error):
                let alert = NSAlert()
                alert.messageText = l10n["The CSV file could not be saved."]
                alert.informativeText = error.localizedDescription
                if let parent { _ = await alert.beginSheetModal(for: parent) } else { _ = alert.runModal() }
                done?(nil)
            }
        }
    }

    // MARK: Language

    /// The UI language outside a SwiftUI environment (AppKit sheets, menu-less paths).
    static var appL10n: L10n {
        L10n(AppLanguage(rawValue: UserDefaults.standard.string(forKey: AppLanguage.storageKey) ?? "") ?? .system)
    }
}

/// The three results commands of the registry (menus and ⌘K): Show Results (⌥⌘R), Copy Methods Text and Export
/// Results CSV…. Declared in `AnalysisCommands` (OdakCore), bound here.
enum ResultsCommands {
    static let ids: Set<String> = [AnalysisCommandID.showResults, AnalysisCommandID.copyMethods,
                                   AnalysisCommandID.exportCSV]

    static var commands: [Command] {
        AnalysisCommands.commands(isAvailable: { availability($0) },
                                  perform: { id, target in perform(id, target) })
            .filter { ids.contains($0.id) }
    }

    static func availability(_ id: String) -> Command.Availability {
        switch id {
        case AnalysisCommandID.copyMethods:
            return { target in ResultsCenter.shared.canCopyMethods(window: window(target)) }
        case AnalysisCommandID.exportCSV:
            return { _ in ResultsCenter.shared.canExport }
        default:
            return { _ in true }
        }
    }

    @MainActor
    static func window(_ target: (any CommandWindow)?) -> WindowModel? {
        (target as? UICommandTarget)?.window ?? (target as? WindowModel)
    }

    @MainActor
    static func perform(_ id: String, _ target: (any CommandWindow)?) {
        let l10n = (target as? UICommandTarget)?.l10n ?? ResultsCenter.appL10n
        let window = window(target)
        run(id, window: window, l10n: l10n)
    }

    /// Runs a results command for `window` (nil: no viewer window is key).
    @MainActor
    static func run(_ id: String, window: WindowModel?, l10n: L10n) {
        let center = ResultsCenter.shared
        switch id {
        case AnalysisCommandID.showResults:
            center.showWindow()
        case AnalysisCommandID.copyMethods:
            if center.copyMethodsText(window: window) {
                window?.toasts.show(l10n["Methods text copied"])
            } else {
                NSSound.beep()
            }
        case AnalysisCommandID.exportCSV:
            center.exportCSV(l10n: l10n, parent: window?.hostWindow ?? NSApp.keyWindow) { urls in
                if let urls, let window {
                    let message = urls.count == 1 ? l10n["Saved 1 file"] : l10n.format("Saved %lld files", urls.count)
                    window.toasts.show(message, reveal: urls)
                }
            }
        default:
            break
        }
    }
}

/// File ▸ Export Results CSV…, Edit ▸ Copy Methods Text and Window ▸ Show Results (names and shortcuts from the
/// registry).
struct ResultsCommandGroups: Commands {
    let l10n: L10n
    let window: WindowModel?
    @Environment(\.openWindow) private var openWindow

    init(l10n: L10n, window: WindowModel?) {
        self.l10n = l10n
        self.window = window
    }

    var body: some Commands {
        // As in `OdakCommands`: the menu bar exists before any window; hand its `openWindow` over once.
        let _ = ResultsCenter.shared.captureOpenWindow(openWindow)
        CommandGroup(after: .importExport) {
            ResultsMenuItem(id: AnalysisCommandID.exportCSV, l10n: l10n, window: window, model: ResultsCenter.shared.model)
        }
        CommandGroup(after: .pasteboard) {
            ResultsMenuItem(id: AnalysisCommandID.copyMethods, l10n: l10n, window: window,
                            model: ResultsCenter.shared.model)
        }
        CommandGroup(after: .windowArrangement) {
            Divider()
            ResultsMenuItem(id: AnalysisCommandID.showResults, l10n: l10n, window: window,
                            model: ResultsCenter.shared.model)
        }
    }
}

/// One results command as a menu item (observes the results so its enabled state follows the analyses).
struct ResultsMenuItem: View {
    let id: String
    let l10n: L10n
    let window: WindowModel?
    @ObservedObject var model: ResultsModel

    var body: some View {
        Button(AppCommands.title(id, l10n)) { ResultsCommands.run(id, window: window, l10n: l10n) }
            .keyboardShortcut(AppCommands.shortcut(id))
            .disabled(!enabled)
    }

    private var enabled: Bool {
        switch id {
        case AnalysisCommandID.copyMethods: return window?.document?.currentAnalysis != nil || !model.sources.isEmpty
        case AnalysisCommandID.exportCSV: return !model.scopedSources.isEmpty
        default: return true
        }
    }
}
