import AppKit

/// The results window's colours (ResultsWindow board, dark and light).
enum ResultsPalette {
    static func hex(_ value: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((value >> 16) & 0xff) / 255, green: CGFloat((value >> 8) & 0xff) / 255,
                blue: CGFloat(value & 0xff) / 255, alpha: alpha)
    }

    /// A colour for dark and light appearances (resolved when drawn).
    static func dynamic(_ dark: UInt32, _ light: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            hex(appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light)
        }
    }

    // Analysis classes (fixed on the board; a dark rim keeps them visible on light backgrounds).
    static let yellow = hex(0xffd60a)
    static let yellowRim = hex(0x7a6200)
    static let red = hex(0xff453a)
    static let redRim = hex(0x7a1a14)
}
