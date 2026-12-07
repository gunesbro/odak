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
        // Flexible: the toolbar gives the centred item the free space between the navigation and the trailing
        // controls, and the title is centred in it (Main board, `flex:1; align-items:center`).
        .frame(minWidth: 160, maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}
