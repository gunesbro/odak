import SwiftUI
import AppKit
import Combine
import LIFKit
import OdakCore

/// The methods sheet (MethodsSheet board): the puncta steps, how cells were made and changed by hand, the
/// parameter table with CSV names, references with DOI links, and the generated paragraph with Copy Methods Text.
/// It describes one analysis; when the series it was opened for differ in parameters a pop-up chooses which, and a
/// note says when they were analysed with different presets. Built with AppKit (`MethodsSheetController`: a much
/// smaller binary than the SwiftUI version), hosted in SwiftUI by this wrapper.
struct MethodsSheet: NSViewRepresentable {
    let model: MethodsModel
    let onDone: () -> Void

    init(model: MethodsModel, onDone: @escaping () -> Void) {
        self.model = model
        self.onDone = onDone
    }

    func makeCoordinator() -> MethodsSheetController {
        MethodsSheetController(model: model, l10n: L10n(code: "en"), onDone: onDone)
    }

    func makeNSView(context: Context) -> NSView {
        context.coordinator.l10n = context.environment.l10n
        context.coordinator.locale = context.environment.locale
        context.coordinator.rebuild()
        return context.coordinator.view
    }

    func updateNSView(_ view: NSView, context: Context) {
        let l10n = context.environment.l10n
        if l10n != context.coordinator.l10n {
            context.coordinator.l10n = l10n
            context.coordinator.locale = context.environment.locale
            context.coordinator.rebuild()
        }
    }

    static let size = NSSize(width: 900, height: 820)
}

/// Builds the methods sheet's views and keeps them in step with the model (choice, language).
@MainActor
final class MethodsSheetController: NSObject {
    let model: MethodsModel
    var l10n: L10n
    var locale = Locale(identifier: "en")
    let onDone: () -> Void
    let view = NSView(frame: NSRect(origin: .zero, size: MethodsSheet.size))
    private var copyButton: NSButton?
    private var observation: AnyCancellable?

    init(model: MethodsModel, l10n: L10n, onDone: @escaping () -> Void) {
        self.model = model
        self.l10n = l10n
        self.onDone = onDone
        super.init()
        view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            view.widthAnchor.constraint(equalToConstant: MethodsSheet.size.width),
            view.heightAnchor.constraint(equalToConstant: MethodsSheet.size.height),
        ])
        observation = model.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.rebuild() } }
        }
    }

    // MARK: Building

    func rebuild() {
        view.subviews.forEach { $0.removeFromSuperview() }
        let a = model.analysis

        let header = column([
            text(l10n["Methods"], size: 15, weight: .semibold),
            text(subtitle(a), size: 12, color: .secondaryLabelColor, width: 852),
        ], spacing: 4)
        if model.choices.count > 1 {
            let popup = NSPopUpButton(frame: .zero, pullsDown: false)
            popup.controlSize = .small
            for choice in model.choices { popup.addItem(withTitle: choiceLabel(choice)) }
            popup.selectItem(at: model.choiceIndex)
            popup.target = self
            popup.action = #selector(choiceChanged(_:))
            popup.setAccessibilityLabel(l10n["Describe"])
            header.addArrangedSubview(popup)
        }
        if model.presetsDiffer {
            header.addArrangedSubview(text("⚠︎ " + l10n.format("These series were analysed with different presets: %@.",
                                                               model.presetNames.joined(separator: ", ")),
                                           size: 11, color: Self.warn, width: 852))
        }

        let left = column([
            card(l10n["PUNCTA — AUTO-QC COUNTER"],
                 l10n["Port of autoQC_counter.ijm @ 3af7b6a (MIT), Singh, Ball & Ganley 2020"],
                 numbered(MethodsWording.steps(a, l10n))),
            card(l10n["CELLS — CELLPROFILER-STYLE"],
                 l10n.format("Matches CellProfiler %@ IdentifyPrimary/SecondaryObjects", MethodsText.cellProfilerVersion),
                 numbered(MethodsWording.cellLines(a, l10n))
                    + [text("✎ " + MethodsWording.editLine(a, l10n), size: 12,
                            color: a.edits.isEmpty ? .secondaryLabelColor : Self.warn, width: 440)]),
            heading(l10n["PARAMETERS"]),
            parameterGrid(a),
            text(l10n["The same values head every exported CSV as “# key: value” lines."], size: 11,
                 color: .secondaryLabelColor, width: 460),
        ], spacing: 14)
        for card in left.arrangedSubviews.prefix(2) {
            card.widthAnchor.constraint(equalTo: left.widthAnchor).isActive = true
        }
        let leftScroll = NSScrollView()
        leftScroll.hasVerticalScroller = true
        leftScroll.autohidesScrollers = true
        leftScroll.drawsBackground = false
        let flipped = FlippedView()
        flipped.addSubview(left)
        left.translatesAutoresizingMaskIntoConstraints = false
        flipped.translatesAutoresizingMaskIntoConstraints = false
        leftScroll.documentView = flipped
        NSLayoutConstraint.activate([
            left.topAnchor.constraint(equalTo: flipped.topAnchor),
            left.leadingAnchor.constraint(equalTo: flipped.leadingAnchor),
            left.trailingAnchor.constraint(equalTo: flipped.trailingAnchor, constant: -4),
            left.bottomAnchor.constraint(equalTo: flipped.bottomAnchor, constant: -8),
            flipped.widthAnchor.constraint(equalTo: leftScroll.contentView.widthAnchor),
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
        paragraph.string = model.paragraph()
        paragraph.isEditable = false
        paragraph.isSelectable = true
        paragraph.drawsBackground = false
        let base = NSFont.systemFont(ofSize: 12.5)
        paragraph.font = NSFont(descriptor: base.fontDescriptor.withDesign(.serif) ?? base.fontDescriptor, size: 12.5)
        paragraph.textColor = .labelColor
        paragraph.textContainerInset = NSSize(width: 10, height: 10)
        paragraph.isVerticallyResizable = true
        paragraph.autoresizingMask = [.width]
        paragraph.textContainer?.widthTracksTextView = true
        paragraph.setAccessibilityLabel(l10n["METHODS TEXT"])
        let paragraphScroll = NSScrollView()
        paragraphScroll.documentView = paragraph
        paragraphScroll.hasVerticalScroller = true
        paragraphScroll.autohidesScrollers = true
        paragraphScroll.borderType = .noBorder
        paragraphScroll.drawsBackground = false
        let paragraphBox = box(paragraphScroll, radius: 8)
        paragraphBox.heightAnchor.constraint(equalToConstant: 330).isActive = true

        let copy = NSButton(title: l10n["Copy Methods Text"], target: self, action: #selector(copyText(_:)))
        copy.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
        copy.imagePosition = .imageLeading
        copy.toolTip = l10n["Copy the paragraph above with its references"]
        copyButton = copy

        let references = NSTextView()
        references.isEditable = false
        references.isSelectable = true
        references.drawsBackground = false
        references.textContainerInset = .zero
        references.textContainer?.lineFragmentPadding = 0
        references.textStorage?.setAttributedString(referenceText())
        references.setAccessibilityLabel(l10n["REFERENCES"])
        references.translatesAutoresizingMaskIntoConstraints = false
        references.heightAnchor.constraint(equalToConstant: 200).isActive = true

        let right = column([
            column([heading(l10n["METHODS TEXT"]),
                    text(l10n["Generated from this analysis — paste into your paper and edit freely"], size: 11,
                         color: .secondaryLabelColor, width: 356)], spacing: 2),
            languageRow, paragraphBox, copy,
            heading(l10n["REFERENCES"]), references,
        ], spacing: 8)
        right.setCustomSpacing(14, after: copy)
        for v in [paragraphBox, references] { v.widthAnchor.constraint(equalTo: right.widthAnchor).isActive = true }

        let footer = text(footerText(a), size: 11, color: .secondaryLabelColor)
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
        view.wantsLayer = true
        view.layer?.backgroundColor = Self.windowColor.cgColor
    }

    // MARK: Pieces

    static let warn = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? ResultsPalette.hex(0xffb340) : ResultsPalette.hex(0xa35200)
    }
    static let raised = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? ResultsPalette.hex(0x303032) : NSColor.white
    }
    static let windowColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? ResultsPalette.hex(0x1e1e20) : ResultsPalette.hex(0xececee)
    }

    /// A label; `width` > 0 wraps it at that width (AppKit labels need it to size their height).
    private func text(_ string: String, size: CGFloat, weight: NSFont.Weight = .regular,
                      color: NSColor = .labelColor, width: CGFloat = 0) -> NSTextField {
        let field = width > 0 ? NSTextField(wrappingLabelWithString: string) : NSTextField(labelWithString: string)
        if width > 0 { field.preferredMaxLayoutWidth = width }
        field.font = NSFont.systemFont(ofSize: size, weight: weight)
        field.textColor = color
        field.isSelectable = false
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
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

    private func numbered(_ items: [String]) -> [NSView] {
        items.enumerated().map { index, item in text("\(index + 1).  " + item, size: 12, width: 440) }
    }

    private func box(_ content: NSView, radius: CGFloat) -> NSView {
        let box = NSBox()
        box.boxType = .custom
        box.cornerRadius = radius
        box.borderColor = .separatorColor
        box.borderWidth = 0.5
        box.fillColor = Self.raised
        box.contentViewMargins = .zero
        box.titlePosition = .noTitle
        box.contentView = content
        box.translatesAutoresizingMaskIntoConstraints = false
        return box
    }

    private func card(_ title: String, _ subtitle: String, _ items: [NSView]) -> NSView {
        let stack = column([column([heading(title), text(subtitle, size: 11, color: .secondaryLabelColor, width: 440)],
                                   spacing: 2)]
                           + items, spacing: 6)
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 12, right: 12)
        return box(stack, radius: 9)
    }

    private func parameterGrid(_ a: SeriesAnalysis) -> NSView {
        let rows = MethodsWording.parameterRows(a, zStepMicrons: model.current.zStepMicrons, l10n)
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

    private func subtitle(_ a: SeriesAnalysis) -> String {
        let date = a.date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(locale))
        return l10n.format("How these numbers were made · %@ · analysed %@", Self.version(a), date)
    }

    static func version(_ a: SeriesAnalysis) -> String {
        if let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String, !build.isEmpty,
           a.odakVersion == LIFKit.version {
            return "Odak \(a.odakVersion) (\(build))"
        }
        return "Odak \(a.odakVersion)"
    }

    private func footerText(_ a: SeriesAnalysis) -> String {
        "\(Self.version(a)) · auto-QC counter 3af7b6a · "
            + l10n.format("CellProfiler %@ pipeline", MethodsText.cellProfilerVersion)
    }

    private func choiceLabel(_ choice: MethodsModel.Choice) -> String {
        let a = choice.analysis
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

    @objc private func copyText(_ sender: Any?) {
        ResultsCenter.copy(model.fullText())
        copyButton?.title = l10n["Copied"]
    }

    @objc private func done(_ sender: Any?) { onDone() }
}

/// A top-down document view for the left column's scroll view.
private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// Presents the methods sheet on a viewer window (AppKit sheet: the viewer's SwiftUI hierarchy stays untouched).
@MainActor
enum MethodsSheetPresenter {
    /// The sheets on screen and their controllers (kept alive while shown).
    private static var shown: [ObjectIdentifier: MethodsSheetController] = [:]

    static func present(_ model: MethodsModel, on parent: NSWindow, l10n: L10n) {
        guard parent.attachedSheet == nil else { return }
        let sheet = NSWindow(contentRect: NSRect(origin: .zero, size: MethodsSheet.size), styleMask: [.titled],
                             backing: .buffered, defer: false)
        let key = ObjectIdentifier(sheet)
        let controller = MethodsSheetController(model: model, l10n: l10n) { [weak parent, weak sheet] in
            if let parent, let sheet { parent.endSheet(sheet) }
            shown[key] = nil
        }
        controller.locale = l10n.locale
        controller.rebuild()
        sheet.contentView = controller.view
        shown[key] = controller
        parent.beginSheet(sheet)
    }
}
