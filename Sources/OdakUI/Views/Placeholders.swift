import SwiftUI

/// Centered window title and subtitle in the toolbar (the design's principal item). The real window title is
/// still set with `navigationTitle` for the Window menu, Mission Control and tabs.
public struct ToolbarTitle: View {
    let title: String
    let subtitle: String

    public init(title: String, subtitle: String) {
        self.title = title
        self.subtitle = subtitle
    }

    public var body: some View {
        VStack(spacing: 1) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.middle)
            Text(subtitle)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        // The window gives it the toolbar's free space (`MainWindow.titleWidth`); centred in it.
        .frame(minWidth: 120, maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}
