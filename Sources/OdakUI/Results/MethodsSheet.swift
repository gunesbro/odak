import AppKit
import Combine
import LIFKit
import OdakCore

/// The methods sheet (MethodsSheet board), in AppKit: the puncta steps, how cells were made and changed by hand,
/// the parameter table with CSV names, references with DOI links, and the generated paragraph with Copy Methods
/// Text. It describes one set of analyses with the same parameters; when the series it was opened for differ in
/// parameters a pop-up chooses which, and a note says when they were analysed with different presets. When an
/// analysis it describes changes while it is open (a new run, an edit, cleared), it says so and stops copying.
@MainActor
final class MethodsSheetController: NSObject {
    static let size = NSSize(width: 900, height: 860)

    let model: MethodsModel
    var l10n: L10n
    var locale: Locale
    let onDone: () -> Void
    /// True while every described analysis is still the one in its document (nil: never changes; tests).
    var isCurrent: (() -> Bool)?
    let view = ResultsFillView(MethodsSheetController.windowColor)
    private var copyButton: NSButton?
    private var observations: [AnyCancellable] = []
    private(set) var stale = false

    init(model: MethodsModel, l10n: L10n, onDone: @escaping () -> Void) {
        self.model = model
        self.l10n = l10n
        self.locale = l10n.locale
        self.onDone = onDone
        super.init()
        view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            view.widthAnchor.constraint(equalToConstant: Self.size.width),
            view.heightAnchor.constraint(greaterThanOrEqualToConstant: 560),
        ])
        observations.append(model.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.rebuild() } }
        })
    }

    /// Re-checks the described analyses whenever `publisher` fires (documents' analyses changed).
    func observe(_ publisher: ObservableObjectPublisher) {
        observations.append(publisher.sink { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.checkCurrent() } }
        })
    }

    func checkCurrent() {
        guard !stale, let isCurrent, !isCurrent() else { return }
        stale = true
        rebuild()
    }

    // MARK: Building

    func rebuild() {
        view.subviews.forEach { $0.removeFromSuperview() }
        let choice = model.current
        let a = choice.analysis

        var headerViews: [NSView] = [
            text(l10n["Methods"], size: 15, weight: .semibold),
            text(subtitle(choice.analyses), size: 12, color: .secondaryLabelColor, width: 852),
        ]
        if model.choices.count > 1 {
            let popup = NSPopUpButton(frame: .zero, pullsDown: false)
            popup.controlSize = .small
            for c in model.choices { popup.addItem(withTitle: choiceLabel(c)) }
            popup.selectItem(at: min(model.choiceIndex, model.choices.count - 1))
            popup.target = self
            popup.action = #selector(choiceChanged(_:))
            popup.setAccessibilityLabel(l10n["Describe"])
            headerViews.append(popup)
        }
        if model.presetsDiffer {
            headerViews.append(text("⚠︎ " + l10n.format("These series were analysed with different presets: %@.",
                                                        model.presetNames.joined(separator: ", ")),
                                    size: 11, color: Self.warn, width: 852))
        }
        if stale {
            headerViews.append(text("⚠︎ " + l10n["An analysis described here has changed since this sheet opened. Close and open Methods again."],
                                    size: 11, color: Self.warn, width: 852))
        }
        let header = column(headerViews, spacing: 4)

        let cardWidth: CGFloat = 436
        let left = column([
            card(l10n["PUNCTA — AUTO-QC COUNTER"],
                 l10n["Port of autoQC_counter.ijm @ 3af7b6a (MIT), Singh, Ball & Ganley 2020"],
                 numbered(MethodsWording.steps(a, l10n), width: cardWidth - 4), width: cardWidth),
            card(l10n["CELLS — CELLPROFILER-STYLE"],
                 l10n.format("Matches CellProfiler %@ IdentifyPrimary/SecondaryObjects", MethodsText.cellProfilerVersion),
                 numbered(MethodsWording.cellLines(a, l10n), width: cardWidth - 4)
                    + [text("✎ " + MethodsWording.editLine(a, l10n), size: 12,
                            color: a.edits.isEmpty ? .secondaryLabelColor : Self.warn, width: cardWidth - 4)],
                 width: cardWidth),
            heading(l10n["PARAMETERS"]),
            parameterGrid(choice),
            text(l10n["The same values head every exported CSV as “# key: value” lines."], size: 11,
                 color: .secondaryLabelColor, width: 460),
        ], spacing: 14)
        let leftScroll = NSScrollView()
        leftScroll.hasVerticalScroller = true
        leftScroll.autohidesScrollers = true
        leftScroll.drawsBackground = false
        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        left.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(left)
        leftScroll.documentView = document
        NSLayoutConstraint.activate([
            left.topAnchor.constraint(equalTo: document.topAnchor),
            left.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            left.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -8),
            document.widthAnchor.constraint(equalTo: leftScroll.contentView.widthAnchor),
            document.topAnchor.constraint(equalTo: leftScroll.contentView.topAnchor),
        ])

        let language = NSSegmentedControl(labels: [l10n["English"], l10n["Turkish"]], trackingMode: .selectOne,
                                          target: self, action: #selector(languageChanged(_:)))
        language.controlSize = .small
        language.selectedSegment = model.language == .tr ? 1 : 0
        language.setAccessibilityLabel(l10n["Text language"])
        let languageRow = NSStackView(views: [text(l10n["Text language"], size: 12, color: .secondaryLabelColor),
                                              language])
        languageRow.spacing = 8

        let paragraph = NSTextView()
        paragraph.isEditable = false
        paragraph.isSelectable = true
        paragraph.drawsBackground = false
        paragraph.textContainerInset = NSSize(width: 10, height: 10)
        paragraph.isVerticallyResizable = true
        paragraph.autoresizingMask = [.width]
        paragraph.textContainer?.widthTracksTextView = true
        paragraph.textStorage?.setAttributedString(Self.paragraphText(model.paragraph()))
        paragraph.setAccessibilityLabel(l10n["METHODS TEXT"])
        let paragraphScroll = NSScrollView()
        paragraphScroll.documentView = paragraph
        paragraphScroll.hasVerticalScroller = true
        paragraphScroll.autohidesScrollers = true
        paragraphScroll.borderType = .noBorder
        paragraphScroll.drawsBackground = false
        let paragraphBox = ResultsFillView(Self.raised, radius: 8)
        paragraphScroll.translatesAutoresizingMaskIntoConstraints = false
        paragraphBox.addSubview(paragraphScroll)
        NSLayoutConstraint.activate([
            paragraphScroll.topAnchor.constraint(equalTo: paragraphBox.topAnchor, constant: 1),
            paragraphScroll.bottomAnchor.constraint(equalTo: paragraphBox.bottomAnchor, constant: -1),
            paragraphScroll.leadingAnchor.constraint(equalTo: paragraphBox.leadingAnchor, constant: 1),
            paragraphScroll.trailingAnchor.constraint(equalTo: paragraphBox.trailingAnchor, constant: -1),
        ])
        // As tall as the text needs (the whole paragraph in view), shrinking with the sheet on small screens.
        let fitting = Self.textHeight(paragraph.textStorage, width: 356 - 2 - 20 - 10) + 28
        let tall = paragraphBox.heightAnchor.constraint(equalToConstant: fitting)
        tall.priority = .defaultLow
        tall.isActive = true
        paragraphBox.heightAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true

        let copy = NSButton(title: l10n["Copy Methods Text"], target: self, action: #selector(copyText(_:)))
        copy.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
        copy.imagePosition = .imageLeading
        copy.toolTip = l10n["Copy the paragraph above with its references"]
        copy.isEnabled = !stale
        copyButton = copy

        let references = NSTextField(labelWithAttributedString: referenceText())
        references.isSelectable = true
        references.allowsEditingTextAttributes = true
        references.lineBreakMode = .byWordWrapping
        references.maximumNumberOfLines = 0
        references.preferredMaxLayoutWidth = 356
        references.setAccessibilityLabel(l10n["REFERENCES"])

        let right = column([
            column([heading(l10n["METHODS TEXT"]),
                    text(l10n["Generated from this analysis — paste into your paper and edit freely"], size: 11,
                         color: .secondaryLabelColor, width: 356)], spacing: 2),
            languageRow, paragraphBox, copy,
            heading(l10n["REFERENCES"]), references,
        ], spacing: 8)
        right.setCustomSpacing(14, after: copy)
        for v in [paragraphBox, references] {
            v.translatesAutoresizingMaskIntoConstraints = false
            v.widthAnchor.constraint(equalToConstant: 356).isActive = true
        }

        let footer = text(footerText(choice.analyses), size: 11, color: .secondaryLabelColor)
        let done = NSButton(title: l10n["Done"], target: self, action: #selector(done(_:)))
        done.keyEquivalent = "\r"
        let separator = NSBox()
        separator.boxType = .separator

        for v in [header, leftScroll, right, separator, footer, done] {
            v.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(v)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: view.topAnchor, constant: 20),
            header.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            header.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -24),
            leftScroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 16),
            leftScroll.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            leftScroll.trailingAnchor.constraint(equalTo: right.leadingAnchor, constant: -24),
            leftScroll.bottomAnchor.constraint(equalTo: separator.topAnchor, constant: -14),
            right.topAnchor.constraint(equalTo: leftScroll.topAnchor),
            right.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
            right.bottomAnchor.constraint(lessThanOrEqualTo: separator.topAnchor, constant: -14),
            right.widthAnchor.constraint(equalToConstant: 356),
            separator.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: done.topAnchor, constant: -14),
            done.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
            done.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -18),
            footer.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            footer.centerYAnchor.constraint(equalTo: done.centerYAnchor),
            footer.trailingAnchor.constraint(lessThanOrEqualTo: done.leadingAnchor, constant: -10),
        ])
    }

    // MARK: Pieces

    static let warn = ResultsPalette.dynamic(0xffb340, 0xa35200)
    static let raised = ResultsPalette.dynamic(0x303032, 0xffffff)
    static let windowColor = ResultsPalette.dynamic(0x1e1e20, 0xececee)

    /// The paragraph in the serif face; the σ₁/σ₂ subscript digits in the system face (the serif face has none, and
    /// the fallback spaced them widely).
    static func paragraphText(_ string: String) -> NSAttributedString {
        let base = NSFont.systemFont(ofSize: 12.5)
        let serif = NSFont(descriptor: base.fontDescriptor.withDesign(.serif) ?? base.fontDescriptor, size: 12.5) ?? base
        let style = NSMutableParagraphStyle()
        style.lineHeightMultiple = 1.15
        let text = NSMutableAttributedString(string: string, attributes: [
            .font: serif, .foregroundColor: NSColor.labelColor, .paragraphStyle: style,
        ])
        let ns = string as NSString
        for digit in ["₁", "₂"] {
            var location = 0
            while location < ns.length {
                let found = ns.range(of: digit, options: [], range: NSRange(location: location, length: ns.length - location))
                guard found.location != NSNotFound else { break }
                text.addAttribute(.font, value: base, range: found)
                location = found.location + found.length
            }
        }
        return text
    }

    static func textHeight(_ storage: NSTextStorage?, width: CGFloat) -> CGFloat {
        guard let storage else { return 200 }
        let rect = storage.boundingRect(with: NSSize(width: width, height: 10_000),
                                        options: [.usesLineFragmentOrigin, .usesFontLeading])
        return ceil(rect.height)
    }

    /// A label (selectable, so a value can be copied); `width` > 0 wraps it at that width.
    private func text(_ string: String, size: CGFloat, weight: NSFont.Weight = .regular,
                      color: NSColor = .labelColor, width: CGFloat = 0) -> NSTextField {
        let field = width > 0 ? NSTextField(wrappingLabelWithString: string) : NSTextField(labelWithString: string)
        field.font = NSFont.systemFont(ofSize: size, weight: weight)
        field.textColor = color
        field.isSelectable = true
        if width > 0 {
            field.preferredMaxLayoutWidth = width
            field.translatesAutoresizingMaskIntoConstraints = false
            field.widthAnchor.constraint(equalToConstant: width).isActive = true
        }
        return field
    }

    private func heading(_ string: String) -> NSTextField {
        text(string, size: 11, weight: .semibold, color: .secondaryLabelColor)
    }

    private func column(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        return stack
    }

    private func numbered(_ items: [String], width: CGFloat) -> [NSView] {
        items.enumerated().map { index, item in text("\(index + 1).  " + item, size: 12, width: width) }
    }

    /// A rounded card (board `.card`) holding a heading, a subtitle and `items`.
    private func card(_ title: String, _ subtitle: String, _ items: [NSView], width: CGFloat) -> NSView {
        let stack = column([column([heading(title), text(subtitle, size: 11, color: .secondaryLabelColor,
                                                         width: width - 4)], spacing: 2)] + items, spacing: 6)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let card = ResultsFillView(Self.raised, radius: 9)
        card.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -12),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            card.widthAnchor.constraint(equalToConstant: width + 24),
        ])
        return card
    }

    private func parameterGrid(_ choice: MethodsModel.Choice) -> NSView {
        let rows = MethodsWording.parameterRows(choice.analyses, zStepMicrons: choice.zStepMicrons, l10n)
        var cells: [[NSView]] = [[l10n["Parameter"], l10n["Value"], l10n["CSV name"]].map {
            text($0, size: 11, weight: .semibold, color: .secondaryLabelColor)
        }]
        for row in rows {
            let key = text(row.key, size: 11, color: .secondaryLabelColor)
            key.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
            cells.append([text(row.label, size: 12), text(row.value, size: 12), key])
        }
        let grid = NSGridView(views: cells)
        grid.rowSpacing = 5
        grid.columnSpacing = 10
        return grid
    }

    /// "How these numbers were made · Odak 1.1.0 (214) · analysed 8 Dec 2026, 14:32" (a date range for several).
    private func subtitle(_ analyses: [SeriesAnalysis]) -> String {
        let facts = MethodsText.SeriesFacts(analyses)
        let style = Date.FormatStyle(date: .abbreviated, time: .shortened).locale(locale)
        var date = facts.firstDate.formatted(style)
        let last = facts.lastDate.formatted(style)
        if last != date { date += " – " + last }
        return l10n.format("How these numbers were made · %@ · analysed %@", Self.version(analyses), date)
    }

    static func version(_ analyses: [SeriesAnalysis]) -> String {
        let versions = MethodsText.SeriesFacts(analyses).versions
        if let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String, !build.isEmpty,
           versions == LIFKit.version {
            return "Odak \(versions) (\(build))"
        }
        return "Odak \(versions)"
    }

    private func footerText(_ analyses: [SeriesAnalysis]) -> String {
        "\(Self.version(analyses)) · auto-QC counter 3af7b6a · "
            + l10n.format("CellProfiler %@ pipeline", MethodsText.cellProfilerVersion)
    }

    private func choiceLabel(_ choice: MethodsModel.Choice) -> String {
        let a = choice.analyses[0]
        return l10n.format("%@ · rThresh %@ · %lld series", a.presetName, MethodsText.decimal(a.parameters.rThresh, 2),
                           choice.subjects.count)
    }

    /// The numbered references, each DOI a link (https://doi.org/…).
    private func referenceText() -> NSAttributedString {
        let out = NSMutableAttributedString()
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11),
                                                         .foregroundColor: NSColor.secondaryLabelColor]
        for (index, reference) in MethodsText.references.enumerated() {
            if index > 0 { out.append(NSAttributedString(string: "\n\n", attributes: attributes)) }
            out.append(Self.citation(reference, number: index + 1, attributes: attributes))
        }
        return out
    }

    /// "n. citation", with "doi:…" linked (added when the citation does not name it).
    static func citation(_ reference: Reference, number: Int,
                         attributes: [NSAttributedString.Key: Any] = [:]) -> NSAttributedString {
        var string = "\(number). " + reference.citation
        guard let doi = reference.doi, let url = URL(string: "https://doi.org/" + doi) else {
            return NSAttributedString(string: string, attributes: attributes)
        }
        let marker = "doi:" + doi
        if !string.contains(marker) { string += ", " + marker }
        let text = NSMutableAttributedString(string: string, attributes: attributes)
        let range = (string as NSString).range(of: marker)
        if range.location != NSNotFound { text.addAttribute(.link, value: url, range: range) }
        return text
    }

    // MARK: Actions

    @objc private func choiceChanged(_ sender: NSPopUpButton) {
        model.choiceIndex = max(0, sender.indexOfSelectedItem)
    }

    @objc private func languageChanged(_ sender: NSSegmentedControl) {
        model.language = sender.selectedSegment == 1 ? .tr : .en
    }

    @objc func copyText(_ sender: Any?) {
        guard !stale else { return }
        ResultsCenter.copy(model.fullText())
        copyButton?.title = l10n["Copied"]
        let title = l10n["Copy Methods Text"]
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            MainActor.assumeIsolated { self?.copyButton?.title = title }
        }
    }

    @objc func done(_ sender: Any?) { onDone() }
}

/// A top-down document view for the left column's scroll view.
private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// The sheet's window: Escape closes it like Done.
private final class MethodsSheetWindow: NSWindow {
    var onCancel: () -> Void = {}
    override func cancelOperation(_ sender: Any?) { onCancel() }
}

/// Presents the methods sheet on a viewer or the results window.
@MainActor
enum MethodsSheetPresenter {
    /// The sheets on screen and their controllers (kept alive while shown).
    private static var shown: [ObjectIdentifier: MethodsSheetController] = [:]

    static func present(_ model: MethodsModel, on parent: NSWindow, l10n: L10n,
                        isCurrent: (() -> Bool)? = nil, changes: ObservableObjectPublisher? = nil) {
        guard parent.attachedSheet == nil else { return }
        let available = (parent.screen ?? NSScreen.main)?.visibleFrame.height ?? MethodsSheetController.size.height
        let height = min(MethodsSheetController.size.height, max(560, available - 60))
        let sheet = MethodsSheetWindow(contentRect: NSRect(x: 0, y: 0, width: MethodsSheetController.size.width,
                                                           height: height),
                                       styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        sheet.contentMinSize = NSSize(width: MethodsSheetController.size.width, height: 560)
        let key = ObjectIdentifier(sheet)
        let controller = MethodsSheetController(model: model, l10n: l10n) { [weak parent, weak sheet] in
            if let parent, let sheet { parent.endSheet(sheet) }
        }
        controller.isCurrent = isCurrent
        if let changes { controller.observe(changes) }
        sheet.onCancel = { [weak controller] in controller?.done(nil) }
        controller.rebuild()
        sheet.contentView = controller.view
        shown[key] = controller
        parent.beginSheet(sheet) { _ in MainActor.assumeIsolated { shown[key] = nil } }
    }
}
