import Foundation
import LIFKit

/// Channel colour sets applied to all visible channels at once (View ▸ Palette, the channel colour menu, MCP
/// `apply_palette`). The colours are `LUTPreset`s, so the result is an ordinary per-channel LUT choice.
public enum Palette: String, CaseIterable, Codable, Sendable {
    /// Red, green, blue (a fourth and later channel grey).
    case rgb
    /// Colour-blind-safe: magenta, green, cyan, yellow (a fifth and later channel grey). Two channels are magenta
    /// and green; a single channel is grey, the most legible on its own.
    case publicationSafe
    /// Every channel grey.
    case grey

    /// The MCP name (`"rgb"`, `"publication_safe"`, `"grey"`).
    public var mcpName: String {
        switch self {
        case .rgb: return "rgb"
        case .publicationSafe: return "publication_safe"
        case .grey: return "grey"
        }
    }

    /// The LUTs for `count` channels, in order.
    public func luts(count: Int) -> [LUTPreset] {
        guard count > 0 else { return [] }
        let sequence: [LUTPreset]
        switch self {
        case .rgb: sequence = [.red, .green, .blue]
        case .publicationSafe: sequence = count == 1 ? [.grey] : [.magenta, .green, .cyan, .yellow]
        case .grey: sequence = []
        }
        return (0..<count).map { $0 < sequence.count ? sequence[$0] : .grey }
    }
}
