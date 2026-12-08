import SwiftUI
import AppKit

/// The results window's chart colours (ResultsWindow board, dark and light).
enum ResultsPalette {
    static func hex(_ value: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((value >> 16) & 0xff) / 255, green: CGFloat((value >> 8) & 0xff) / 255,
                blue: CGFloat(value & 0xff) / 255, alpha: alpha)
    }

    static let separator = Color(nsColor: .separatorColor)
    static let control = Color(nsColor: .tertiaryLabelColor)

    // Analysis classes (fixed on the board; a dark rim keeps them visible on light backgrounds).
    static let yellow = Color(nsColor: hex(0xffd60a))
    static let yellowRim = Color(nsColor: hex(0x7a6200))
    static let red = Color(nsColor: hex(0xff453a))
    static let redRim = Color(nsColor: hex(0x7a1a14))
}
