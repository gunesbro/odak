import Foundation
import SwiftUI

/// The UI language choice stored in `@AppStorage(AppLanguage.storageKey)`. Settings ▸ General (Task 9b)
/// shows the picker; this file provides the mechanism.
public enum AppLanguage: String, CaseIterable, Sendable {
    case system, en, tr

    public static let storageKey = "appLanguage"
    /// Languages the String Catalog has; the first is the development language.
    public static let supported = ["en", "tr"]

    /// The concrete language code to load strings for.
    public func resolved(preferred: [String] = Locale.preferredLanguages) -> String {
        switch self {
        case .en: return "en"
        case .tr: return "tr"
        case .system:
            return Bundle.preferredLocalizations(from: Self.supported, forPreferences: preferred).first ?? "en"
        }
    }
}

/// Looks up UI strings in `Localizable.xcstrings` (and in any further String Catalog of the module, such as
/// `Analyze.xcstrings`, consulted after it) for an explicit language.
///
/// SwiftUI's `Text(_:bundle:)` uses `\.locale` only for formatting, not for choosing the table, so a language
/// override needs its own lookup. Strings come from `<lang>.lproj` in the module bundle when the build compiled
/// the String Catalog (Xcode does); the SwiftPM command-line build copies `Localizable.xcstrings` as is, and
/// then the catalog's JSON is read directly (CI exercises this path). Keys are the English strings. Views read
/// it from the environment (`@Environment(\.l10n)`), so changing the language re-renders without a relaunch.
///
/// `@unchecked Sendable`: `Bundle` is thread-safe for lookups and the table is immutable after init.
public struct L10n: @unchecked Sendable, Equatable {
    public let languageCode: String
    public let locale: Locale
    private let bundle: Bundle?
    private let table: [String: String]?
    /// Further compiled tables of `bundle` (one per extra String Catalog), looked up after `Localizable`.
    private let extraTables: [String]

    public init(_ language: AppLanguage = .system) {
        self.init(code: language.resolved())
    }

    public init(code: String) {
        languageCode = code
        locale = Locale(identifier: code)
        if let path = ResourceBundle.module.path(forResource: code, ofType: "lproj"), let lproj = Bundle(path: path) {
            bundle = lproj
            table = nil
            extraTables = (lproj.paths(forResourcesOfType: "strings", inDirectory: nil))
                .map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent }
                .filter { $0 != "Localizable" }
                .sorted()
        } else {
            // SwiftPM CLI builds copy the catalogs instead of compiling them: read their JSON.
            bundle = nil
            table = XCStringsTable.shared.strings(for: code)
            extraTables = []
        }
    }

    public static func == (lhs: L10n, rhs: L10n) -> Bool { lhs.languageCode == rhs.languageCode }

    /// The translation of `key` (an English UI string), or `key` itself when it has none.
    public subscript(_ key: String) -> String {
        if let bundle {
            let value = bundle.localizedString(forKey: key, value: Self.missing, table: nil)
            if value != Self.missing { return value }
            for name in extraTables {
                let extra = bundle.localizedString(forKey: key, value: Self.missing, table: name)
                if extra != Self.missing { return extra }
            }
            return key
        }
        return table?[key] ?? key
    }

    /// What a compiled table returns for a key it does not have.
    private static let missing = "\u{1}odak-missing\u{1}"

    /// `String(format:)` with a translated format string and this language's locale.
    public func format(_ key: String, _ arguments: CVarArg...) -> String {
        String(format: self[key], locale: locale, arguments: arguments)
    }

    /// True when the compiled `<lang>.lproj` was found (diagnostics for tests).
    public var usesCompiledTable: Bool { bundle != nil }
}

/// Reads the String Catalogs directly (JSON); used only when no compiled `.lproj` exists. `Localizable.xcstrings`
/// comes first; every other catalog of the module (`Analyze.xcstrings`, …) adds the keys it does not have.
private final class XCStringsTable: @unchecked Sendable {
    static let shared = XCStringsTable()
    private let entries: [String: Any]

    private init() {
        let bundle = ResourceBundle.module
        let others = (bundle.urls(forResourcesWithExtension: "xcstrings", subdirectory: nil) ?? [])
            .filter { $0.deletingPathExtension().lastPathComponent != "Localizable" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        let urls = [bundle.url(forResource: "Localizable", withExtension: "xcstrings")].compactMap { $0 } + others
        var merged: [String: Any] = [:]
        for url in urls {
            guard let data = try? Data(contentsOf: url),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let strings = json["strings"] as? [String: Any] else { continue }
            merged.merge(strings) { first, _ in first }
        }
        entries = merged
    }

    func strings(for code: String) -> [String: String] {
        var out: [String: String] = [:]
        for (key, value) in entries {
            guard let entry = value as? [String: Any],
                  let localizations = entry["localizations"] as? [String: Any],
                  let lang = localizations[code] as? [String: Any],
                  let unit = lang["stringUnit"] as? [String: Any],
                  let text = unit["value"] as? String else { continue }
            out[key] = text
        }
        return out
    }
}

private struct L10nKey: EnvironmentKey {
    static let defaultValue = L10n(code: "en")
}

extension EnvironmentValues {
    /// The UI string table for the chosen language.
    public var l10n: L10n {
        get { self[L10nKey.self] }
        set { self[L10nKey.self] = newValue }
    }
}

extension View {
    /// Applies a UI language to a view tree: string lookup (`\.l10n`) and formatting (`\.locale`).
    public func localized(_ l10n: L10n) -> some View {
        environment(\.l10n, l10n).environment(\.locale, l10n.locale)
    }
}
