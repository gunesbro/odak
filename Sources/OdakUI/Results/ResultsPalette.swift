import SwiftUI
import AppKit

/// The results window's and methods sheet's colours (ResultsWindow / MethodsSheet boards, dark and light).
enum ResultsPalette {
    static func adaptive(dark: NSColor, light: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }

    static func hex(_ value: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((value >> 16) & 0xff) / 255, green: CGFloat((value >> 8) & 0xff) / 255,
                blue: CGFloat(value & 0xff) / 255, alpha: alpha)
    }

    static let window = adaptive(dark: hex(0x1e1e20), light: hex(0xececee))
    static let bar = adaptive(dark: hex(0x2b2b2d), light: hex(0xf6f6f7))
    static let side = adaptive(dark: hex(0x242426), light: hex(0xf0f0f2))
    static let inset = adaptive(dark: hex(0x1a1a1c), light: hex(0xe2e2e5))
    static let raised = adaptive(dark: hex(0x303032), light: hex(0xffffff))
    static let line = adaptive(dark: hex(0x121214), light: hex(0xd6d6da))
    static let separator = adaptive(dark: NSColor(white: 1, alpha: 0.12), light: NSColor(white: 0, alpha: 0.12))
    static let zebra = adaptive(dark: NSColor(white: 1, alpha: 0.035), light: NSColor(white: 0, alpha: 0.03))
    static let group = adaptive(dark: hex(0x2a2a2c), light: hex(0xe6e6e9))
    static let control = adaptive(dark: hex(0x7c7c80), light: hex(0x85858b))
    static let warn = adaptive(dark: hex(0xffb340), light: hex(0xa35200))

    // Analysis classes (fixed on the board; a dark rim keeps them visible on light backgrounds).
    static let yellow = Color(nsColor: hex(0xffd60a))
    static let yellowRim = Color(nsColor: hex(0x7a6200))
    static let red = Color(nsColor: hex(0xff453a))
    static let redRim = Color(nsColor: hex(0x7a1a14))
    static let black = Color(nsColor: hex(0x8e8e93))
    static let classRim = adaptive(dark: NSColor(white: 0, alpha: 0), light: NSColor(white: 0, alpha: 0.45))
}
