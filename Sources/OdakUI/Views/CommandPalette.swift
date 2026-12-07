import SwiftUI
import AppKit
import OdakCore

/// The ⌘K command palette (Palette design board): a sheet over the window with the search field focused,
/// up to a screenful of results (icon, name with the matched letters in bold, one-line description, shortcut),
/// ↑↓ to move, ⏎ to run, ⇥ to fill in values, Esc to close. Logic in `CommandPaletteModel`.
struct CommandPalette: View {
    @StateObject private var model: CommandPaletteModel
    @Environment(\.dismiss) private var dismiss
    private let l10n: L10n

    init(window: WindowModel, l10n: L10n) {
        _model = StateObject(wrappedValue: CommandPaletteModel(window: window, l10n: l10n))
        self.l10n = l10n
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            results
            if let message = model.message {
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .accessibilityAddTraits(.updatesFrequently)
            }
            Divider()
            footer
        }
        .frame(width: 560, height: 420)
        .onExitCommand { handle(.cancel) }
    }

    // MARK: Parts

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            if let prompt = model.prompt {
                Text(prompt.title)
                    .font(.system(size: 13, weight: .medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.18), in: RoundedRectangle(cornerRadius: 5))
                    .fixedSize()
            }
            PaletteField(text: $model.query,
                         placeholder: model.prompt?.hint ?? l10n["Type a command or its MCP name"],
                         accessibilityLabel: model.prompt?.hint ?? l10n["Command"],
                         onKey: handle)
            KeyCap("esc").foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .frame(height: 48)
    }

    private var results: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 1) {
                    ForEach(Array(model.rows.enumerated()), id: \.element.id) { i, row in
                        PaletteRow(row: row, selected: i == model.selection)
                            .id(row.id)
                            .onTapGesture {
                                model.select(i)
                                handle(.submit)
                            }
                    }
                }
                .padding(6)
            }
            .overlay {
                if model.rows.isEmpty, model.prompt == nil {
                    Text(l10n["No matching command"])
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
            }
            .onChange(of: model.selection) { _, selection in
                guard model.rows.indices.contains(selection) else { return }
                proxy.scrollTo(model.rows[selection].id)
            }
        }
        .frame(maxHeight: .infinity)
    }

    private var footer: some View {
        HStack(spacing: 14) {
            HStack(spacing: 5) {
                KeyCap("↑")
                KeyCap("↓")
                Text(l10n["navigate"])
            }
            HStack(spacing: 5) {
                KeyCap("⏎")
                Text(l10n["run"])
            }
            HStack(spacing: 5) {
                KeyCap("⇥")
                Text(l10n["fill argument"])
            }
            Spacer(minLength: 8)
            Text(l10n["Same commands available to AI agents via MCP"])
                .lineLimit(1)
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .frame(height: 34)
    }

    // MARK: Keys

    private func handle(_ key: PaletteField.Key) {
        switch key {
        case .up: model.moveSelection(by: -1)
        case .down: model.moveSelection(by: 1)
        case .tab: model.complete()
        case .submit: if model.submit() { dismiss() }
        case .cancel: if model.cancel() { dismiss() }
        }
    }
}

/// One result: icon, title (matched letters bold), description, shortcut.
private struct PaletteRow: View {
    let row: CommandPaletteModel.Row
    let selected: Bool

    var body: some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(selected ? Color.white.opacity(0.22) : Color.secondary.opacity(0.15))
                .frame(width: 26, height: 26)
                .overlay(Image(systemName: row.symbol).font(.system(size: 12, weight: .semibold)))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                title
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                if !row.summary.isEmpty {
                    Text(row.summary)
                        .font(.system(size: 11))
                        .foregroundStyle(selected ? Color.white : Color.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if let shortcut = row.shortcut {
                Text(verbatim: shortcut)
                    .font(.system(size: 11).monospaced())
                    .foregroundStyle(selected ? Color.white : Color.secondary)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 44)
        .foregroundStyle(selected ? Color.white : Color.primary)
        .background(selected ? Color.accentColor : Color.clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
    }

    /// The title with the matched characters in bold (runs of `Text`, so no attributed-string key paths).
    private var title: Text {
        guard !row.highlights.isEmpty else { return Text(verbatim: row.title) }
        let bold = Set(row.highlights)
        var out = Text(verbatim: "")
        var run = ""
        var runIsBold = false
        func flush() {
            guard !run.isEmpty else { return }
            let part = Text(verbatim: run)
            out = out + (runIsBold ? part.bold() : part)
            run = ""
        }
        for (i, character) in row.title.enumerated() {
            let isBold = bold.contains(i)
            if isBold != runIsBold {
                flush()
                runIsBold = isBold
            }
            run.append(character)
        }
        flush()
        return out
    }
}

/// The palette's search field: an AppKit text field so ↑↓, ⏎, ⇥ and Esc reach the palette instead of the field
/// editor, focused as soon as it is on screen.
struct PaletteField: NSViewRepresentable {
    enum Key {
        case up, down, tab, submit, cancel
    }

    @Binding var text: String
    var placeholder: String
    var accessibilityLabel: String
    var onKey: (Key) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> FocusingTextField {
        let field = FocusingTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 15)
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.lineBreakMode = .byTruncatingTail
        field.delegate = context.coordinator
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        update(field)
        return field
    }

    func updateNSView(_ field: FocusingTextField, context: Context) {
        context.coordinator.parent = self
        update(field)
    }

    private func update(_ field: FocusingTextField) {
        if field.stringValue != text {
            field.stringValue = text
            // Completion (⇥) puts the caret after the text.
            field.currentEditor()?.selectedRange = NSRange(location: (text as NSString).length, length: 0)
        }
        if field.placeholderString != placeholder { field.placeholderString = placeholder }
        field.setAccessibilityLabel(accessibilityLabel)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: PaletteField

        init(_ parent: PaletteField) {
            self.parent = parent
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.moveUp(_:)): parent.onKey(.up)
            case #selector(NSResponder.moveDown(_:)): parent.onKey(.down)
            case #selector(NSResponder.insertTab(_:)): parent.onKey(.tab)
            case #selector(NSResponder.insertNewline(_:)): parent.onKey(.submit)
            case #selector(NSResponder.cancelOperation(_:)): parent.onKey(.cancel)
            default: return false
            }
            return true
        }
    }

    /// Takes keyboard focus when it enters a window (the palette opens ready to type).
    final class FocusingTextField: NSTextField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            Task { @MainActor [weak self] in
                guard let self, let window = self.window else { return }
                window.makeFirstResponder(self)
            }
        }
    }
}
