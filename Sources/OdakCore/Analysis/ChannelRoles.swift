import Foundation
import LIFKit

/// Which channel plays which part in a tandem-LC3 analysis (0-based channel indices; nil: not assigned).
///
/// `red` is the mRFP channel (puncta are detected on it), `green` the GFP channel (compared with mRFP to tell
/// yellow from red-only), `nuclei` the nuclear stain that seeds automatic cells (optional: without it cells are
/// marked by hand).
public struct ChannelRoles: Sendable, Codable, Equatable, Hashable {
    public var nuclei: Int?
    public var red: Int?
    public var green: Int?

    public enum Role: String, Sendable, Codable, CaseIterable {
        case nuclei, red, green

        /// English name, as the methods text and error sentences use it.
        public var name: String {
            switch self {
            case .nuclei: return "nuclear"
            case .red: return "mRFP (red)"
            case .green: return "GFP (green)"
            }
        }
    }

    public init(nuclei: Int? = nil, red: Int? = nil, green: Int? = nil) {
        self.nuclei = nuclei
        self.red = red
        self.green = green
    }

    /// No role assigned (a preset that guesses the roles per series).
    public var isEmpty: Bool { nuclei == nil && red == nil && green == nil }

    public subscript(role: Role) -> Int? {
        get {
            switch role {
            case .nuclei: return nuclei
            case .red: return red
            case .green: return green
            }
        }
        set {
            switch role {
            case .nuclei: nuclei = newValue
            case .red: red = newValue
            case .green: green = newValue
            }
        }
    }

    /// Lossy decoding (sidecar and presets rule): a missing or malformed index is nil.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        nuclei = (try? c.decodeIfPresent(Int.self, forKey: .nuclei)) ?? nil
        red = (try? c.decodeIfPresent(Int.self, forKey: .red)) ?? nil
        green = (try? c.decodeIfPresent(Int.self, forKey: .green)) ?? nil
    }

    private enum CodingKeys: String, CodingKey { case nuclei, red, green }

    /// Guesses the roles from channel names and LUT colours: DAPI / Hoechst / blue → nuclei; mRFP / RFP / mCherry /
    /// red → red; GFP / EGFP / green → green. A name says more than a colour. A role is left nil when no channel
    /// or more than one equally good channel fits it (unsure), and no channel is given two roles.
    public static func guess(from channels: [LIFChannel]) -> ChannelRoles {
        // Each channel suggests at most one role, with a strength (2: its name, 1: only its LUT colour).
        var candidates: [Role: [(channel: Int, strength: Int)]] = [:]
        for (i, channel) in channels.enumerated() {
            if let role = role(forName: channel.lutName) {
                candidates[role, default: []].append((i, 2))
            } else if let role = role(forLUT: channel.defaultLUT) {
                candidates[role, default: []].append((i, 1))
            }
        }
        var roles = ChannelRoles()
        for role in Role.allCases {
            guard let list = candidates[role], let best = list.map(\.strength).max() else { continue }
            let top = list.filter { $0.strength == best }
            if top.count == 1 { roles[role] = top[0].channel }
        }
        return roles
    }

    /// The role a channel name points to (DAPI, Hoechst, mRFP, mCherry, GFP, …), or nil. Plain colour words
    /// ("Red", Leica's usual LUT names) count as names too.
    static func role(forName name: String) -> Role? {
        let tokens = name.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        func any(_ test: (String) -> Bool) -> Bool { tokens.contains(where: test) }
        if any({ $0.hasPrefix("dapi") || $0.hasPrefix("hoechst") || $0 == "blue" || $0 == "nuclei" || $0 == "nuclear" }) {
            return .nuclei
        }
        let red = any { $0.contains("rfp") || $0.contains("cherry") || $0 == "red" || $0.contains("dsred")
            || $0.contains("tomato") }
        let green = any { $0.contains("gfp") || $0 == "green" }
        if red != green { return red ? .red : .green }
        return nil
    }

    static func role(forLUT lut: LUTPreset) -> Role? {
        switch lut {
        case .blue: return .nuclei
        case .red: return .red
        case .green: return .green
        default: return nil
        }
    }

    /// The first problem with these roles for `channelCount` channels, or nil: `red` and `green` must be set,
    /// in range and different; `nuclei` (when `needsNuclei`) set, in range and not one of the other two.
    public func problem(channelCount: Int, needsNuclei: Bool) -> AnalysisError? {
        var required: [Role] = [.red, .green]
        if needsNuclei { required.append(.nuclei) }
        for role in required {
            guard let c = self[role] else {
                return role == .nuclei ? .noNuclearChannel : .missingRole(role)
            }
            guard c >= 0, c < channelCount else {
                return .roleOutOfRange(role, channel: c, channelCount: channelCount)
            }
        }
        if let nuclei, !needsNuclei, nuclei < 0 || nuclei >= channelCount {
            return .roleOutOfRange(.nuclei, channel: nuclei, channelCount: channelCount)
        }
        let used = [red, green, needsNuclei ? nuclei : nil].compactMap { $0 }
        if Set(used).count != used.count, let c = used.first(where: { c in used.filter { $0 == c }.count > 1 }) {
            return .duplicateRole(channel: c)
        }
        return nil
    }
}
