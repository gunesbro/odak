import SwiftUI
import AppKit
import Combine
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

/// What the toolbar and the menu items show, published only when it changes (not for a selection, a scroll or a
/// collapsed group), so they are not rebuilt on every key press in the table.
@MainActor
public final class ResultsStatus: ObservableObject {
    public private(set) var isEmpty = true
    public private(set) var fileCount = 0
    public private(set) var firstFile = ""
    public private(set) var seriesCount = 0
    public private(set) var cellCount = 0
    public private(set) var fileIDs: [DocumentID] = []
    public private(set) var fileNames: [String] = []
    public private(set) var scope: ResultsModel.Scope = .all

    func update(from model: ResultsModel) {
        let files = model.analysedFiles
        let ids = files.map(\.id), names = files.map(\.name)
        let first = model.scopedSources.first?.item.file ?? ""
        let changed = isEmpty != model.isEmpty || fileCount != model.fileCount || firstFile != first
            || seriesCount != model.seriesCount || cellCount != model.cellCount || fileIDs != ids
            || fileNames != names || scope != model.scope
        guard changed else { return }
        objectWillChange.send()
        isEmpty = model.isEmpty
        fileCount = model.fileCount
        firstFile = first
        seriesCount = model.seriesCount
        cellCount = model.cellCount
        fileIDs = ids
        fileNames = names
        scope = model.scope
    }
}

/// The app's one results window: its model, opening it, export, copying the methods text, revealing a row in its
/// viewer window. Owned here (not by the window's view) so the menu commands work while the window is closed.
@MainActor
public final class ResultsCenter: ObservableObject {
    /// The window scene's id (`Window(…, id:)` in the app).
    public static let windowID = "results"
    public static let shared = ResultsCenter(viewer: .shared)

    public let model: ResultsModel
    public let status = ResultsStatus()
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
    private var observation: AnyCancellable?
    private var statusPending = false

    /// `follows`: the model reads `viewer`'s documents (false: tests feed it with `setSources`).
    init(viewer: ViewerState, follows: Bool = true) {
        self.viewer = viewer
        model = ResultsModel(viewer: follows ? viewer : nil)
        observation = model.objectWillChange.sink { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleStatus() }
        }
    }

    private func scheduleStatus() {
        guard !statusPending else { return }
        statusPending = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.statusPending = false
                self.status.update(from: self.model)
            }
        }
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
            return [MethodsSubject(file: doc.file.url.lastPathComponent, analysis: a, zStepMicrons: step,
                                   key: ResultsSeriesKey(document: doc.id, series: doc.selectedSeries))]
        }
        return resultsMethodsSubjects()
    }

    /// The selected series of the results window, else every one in its scope.
    public func resultsMethodsSubjects() -> [MethodsSubject] {
        model.rebuildNow()
        let selected = model.selectedSeries
        return (selected.isEmpty ? model.scopedSources : selected).map(MethodsSubject.init)
    }

    /// True while every subject's analysis is still the one in its document.
    func isCurrent(_ subjects: [MethodsSubject]) -> Bool {
        subjects.allSatisfy { s in
            guard let key = s.key else { return true }
            return viewer.documents.first { $0.id == key.document }?.analysis(for: key.series) == s.analysis
        }
    }

    public func canCopyMethods(window: WindowModel?) -> Bool {
        window?.document?.currentAnalysis != nil || !model.sources.isEmpty
    }

    /// Copy Methods Text: the paragraph and references of the analyses `methodsSubjects` picks. When they were
    /// analysed with different parameters, one paragraph per parameter set, each headed by its series. Returns the
    /// number of parameter sets described (0: nothing to describe).
    @discardableResult
    public func copyMethodsText(window: WindowModel?, language: MethodsModel.Language = .en,
                                l10n: L10n = L10n(code: "en")) -> Int {
        let subjects = methodsSubjects(window: window)
        guard !subjects.isEmpty else { return 0 }
        let methods = MethodsModel(subjects: subjects)
        Self.copy(methods.allChoicesText(language, l10n: l10n))
        return methods.choices.count
    }

    /// Opens the methods sheet on `parent` (the results window) for its selection (or scope).
    public func showMethodsSheet(parent: NSWindow? = nil) {
        let subjects = resultsMethodsSubjects()
        guard !subjects.isEmpty else { return }
        let methods = MethodsModel(subjects: subjects)
        self.methods = methods
        guard let parent else { return }
        MethodsSheetPresenter.present(methods, on: parent, l10n: Self.appL10n,
                                      isCurrent: { [weak self] in self?.isCurrent(subjects) ?? true },
                                      changes: model.objectWillChange)
    }

    static func copy(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    // MARK: Export

    public var canExport: Bool { !model.scopedSources.isEmpty }

    /// Export CSV…: a save panel (sheet on `parent`) with the option to save the per-spot table as a second file;
    /// what is written is read when the panel closes (the table as shown then) and written off the main actor.
    /// `document` limits the export to that file (from a viewer window). `done` gets the files written (or nil).
    public func exportCSV(l10n: L10n, parent: NSWindow?, document: DocumentID? = nil,
                          done: (@MainActor @Sendable ([URL]?) -> Void)? = nil) {
        model.rebuildNow()
        guard !model.exportContent(document: document).items.isEmpty else {
            NSSound.beep()
            done?(nil)
            return
        }
        let store = exportStore
        let lifURL = document.flatMap { id in model.sources.first { $0.document == id }?.fileURL }
            ?? model.singleFileURL
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = ResultsCSVExport.defaultName(fileURL: lifURL, l10n: l10n)
        panel.directoryURL = ResultsCSVExport.initialFolder(store: store,
                                                            lifURL: lifURL ?? model.scopedSources.first?.fileURL)
        let check = NSButton(checkboxWithTitle: l10n["Also save the per-spot table as a second file"], target: nil,
                             action: nil)
        check.state = store.defaults.bool(forKey: ResultsCSVExport.spotsKey) ? .on : .off
        check.sizeToFit()
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: check.frame.width + 40, height: check.frame.height + 20))
        check.frame.origin = NSPoint(x: 20, y: 10)
        accessory.addSubview(check)
        panel.accessoryView = accessory
        Task { @MainActor [weak self] in
            guard let self else { return }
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
            var spotsURL = spots ? ResultsCSVExport.spotsURL(for: url) : nil
            if let target = spotsURL, ResultsCSVExport.exists(target) {
                switch await Self.askAboutSpotsFile(target, parent: parent, l10n: l10n) {
                case .alertFirstButtonReturn: break   // replace
                case .alertSecondButtonReturn: spotsURL = resolveConflict(target, policy: .addNumber)
                default:
                    done?(nil)
                    return
                }
            }
            // The table as it is now (an analysis may have changed while the panel was open).
            self.model.rebuildNow()
            let content = self.model.exportContent(document: document)
            let items = content.items, rows = content.rows, spotsTarget = spotsURL
            let result = await Task.detached(priority: .userInitiated) {
                try ResultsCSVExport.write(items: items, rows: rows, to: url, spotsURL: spotsTarget)
            }.result
            switch result {
            case .success(let urls):
                self.show(notice: urls.count == 1 ? l10n["Saved 1 file"] : l10n.format("Saved %lld files", urls.count))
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

    /// "…_spots.csv already exists": Replace (first button), Keep Both (second) or Cancel.
    static func askAboutSpotsFile(_ url: URL, parent: NSWindow?, l10n: L10n) async -> NSApplication.ModalResponse {
        let alert = NSAlert()
        alert.messageText = l10n.format("“%@” already exists. Replace it?", url.lastPathComponent)
        alert.informativeText = l10n["It holds the per-spot table of an earlier export."]
        alert.addButton(withTitle: l10n["Replace"])
        alert.addButton(withTitle: l10n["Keep Both"])
        alert.addButton(withTitle: l10n["Cancel"])
        if let parent { return await alert.beginSheetModal(for: parent) }
        return alert.runModal()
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
        run(id, window: window(target), l10n: l10n)
    }

    /// Runs a results command for `window` (nil: no viewer window is key).
    @MainActor
    static func run(_ id: String, window: WindowModel?, l10n: L10n) {
        let center = ResultsCenter.shared
        switch id {
        case AnalysisCommandID.showResults:
            center.showWindow()
        case AnalysisCommandID.copyMethods:
            let sets = center.copyMethodsText(window: window, l10n: l10n)
            guard sets > 0 else {
                NSSound.beep()
                return
            }
            let message = sets == 1 ? l10n["Methods text copied"]
                : l10n.format("Methods text copied: %lld parameter sets, one paragraph each", sets)
            if let window { window.toasts.show(message) } else { center.show(notice: message) }
        case AnalysisCommandID.exportCSV:
            let document = window?.document?.currentAnalysis != nil ? window?.document?.id : nil
            center.exportCSV(l10n: l10n, parent: window?.hostWindow ?? NSApp.keyWindow, document: document) { urls in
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
            ResultsMenuItem(id: AnalysisCommandID.exportCSV, l10n: l10n, window: window, status: ResultsCenter.shared.status)
        }
        CommandGroup(after: .pasteboard) {
            ResultsMenuItem(id: AnalysisCommandID.copyMethods, l10n: l10n, window: window,
                            status: ResultsCenter.shared.status)
        }
        CommandGroup(after: .windowArrangement) {
            Divider()
            ResultsMenuItem(id: AnalysisCommandID.showResults, l10n: l10n, window: window,
                            status: ResultsCenter.shared.status)
        }
    }
}

/// One results command as a menu item (enabled state from `ResultsStatus`, which changes only when results come
/// or go).
struct ResultsMenuItem: View {
    let id: String
    let l10n: L10n
    let window: WindowModel?
    @ObservedObject var status: ResultsStatus

    var body: some View {
        Button(AppCommands.title(id, l10n)) { ResultsCommands.run(id, window: window, l10n: l10n) }
            .keyboardShortcut(AppCommands.shortcut(id))
            .disabled(!enabled)
    }

    private var enabled: Bool {
        switch id {
        case AnalysisCommandID.copyMethods: return window?.document?.currentAnalysis != nil || !status.isEmpty
        case AnalysisCommandID.exportCSV: return !status.isEmpty
        default: return true
        }
    }
}
