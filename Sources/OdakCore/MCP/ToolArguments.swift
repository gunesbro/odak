import Foundation
import LIFMCP

/// The `arguments` object of one `tools/call`, with typed accessors.
///
/// Malformed arguments (wrong type, missing required value, unknown name, value outside the schema) are
/// protocol errors: every accessor throws `MCPError.invalidParams` (-32602) with an English sentence that names
/// the tool and the argument. JSON `null` counts as absent.
public struct ToolArguments: Sendable {
    public let tool: String
    public let values: [String: JSONValue]

    /// Rejects anything that is not an object, and names that are not in `allowed` (the schema's properties).
    public init(tool: String, arguments: JSONValue, allowed: Set<String>) throws {
        self.tool = tool
        switch arguments {
        case .null: values = [:]
        case .object(let o): values = o.filter { !$0.value.isNull }
        default: throw MCPError.invalidParams("\(tool): arguments must be a JSON object.")
        }
        let unknown = values.keys.filter { !allowed.contains($0) }.sorted()
        if !unknown.isEmpty {
            let names = unknown.map { "\"\($0)\"" }.joined(separator: ", ")
            let known = allowed.isEmpty ? "it takes no arguments" : "it accepts " + allowed.sorted().joined(separator: ", ")
            throw MCPError.invalidParams("\(tool) does not take the argument\(unknown.count == 1 ? "" : "s") \(names); \(known).")
        }
    }

    public func has(_ key: String) -> Bool { values[key] != nil }

    private func invalid(_ key: String, _ expectation: String) -> MCPError {
        MCPError.invalidParams("\(tool): \"\(key)\" must be \(expectation).")
    }

    private func missing(_ key: String, _ expectation: String) -> MCPError {
        MCPError.invalidParams("\(tool): \"\(key)\" is required and must be \(expectation).")
    }

    // MARK: Integers

    public func int(_ key: String, in range: ClosedRange<Int>? = nil) throws -> Int? {
        guard let value = values[key] else { return nil }
        let expectation = range.map { "an integer from \($0.lowerBound) to \($0.upperBound)" } ?? "an integer"
        guard let i = value.intValue else { throw invalid(key, expectation) }
        if let range, !range.contains(i) { throw invalid(key, expectation) }
        return i
    }

    public func requiredInt(_ key: String, in range: ClosedRange<Int>? = nil) throws -> Int {
        guard has(key) else {
            throw missing(key, range.map { "an integer from \($0.lowerBound) to \($0.upperBound)" } ?? "an integer")
        }
        return try int(key, in: range)!
    }

    // MARK: Numbers

    public func double(_ key: String, in range: ClosedRange<Double>? = nil) throws -> Double? {
        guard let value = values[key] else { return nil }
        let expectation = range.map { "a number from \(Self.format($0.lowerBound)) to \(Self.format($0.upperBound))" }
            ?? "a number"
        guard let d = value.doubleValue, d.isFinite else { throw invalid(key, expectation) }
        if let range, !range.contains(d) { throw invalid(key, expectation) }
        return d
    }

    // MARK: Booleans

    public func bool(_ key: String) throws -> Bool? {
        guard let value = values[key] else { return nil }
        guard let b = value.boolValue else { throw invalid(key, "true or false") }
        return b
    }

    // MARK: Strings

    public func string(_ key: String) throws -> String? {
        guard let value = values[key] else { return nil }
        guard let s = value.stringValue else { throw invalid(key, "a string") }
        return s
    }

    public func requiredString(_ key: String) throws -> String {
        guard has(key) else { throw missing(key, "a string") }
        let s = try string(key)!
        guard !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw invalid(key, "a non-empty string") }
        return s
    }

    /// One of `choices` (keys are the accepted strings, case-sensitive as listed in the schema).
    public func choice<T>(_ key: String, _ choices: KeyValuePairs<String, T>) throws -> T? {
        guard let value = values[key] else { return nil }
        let list = choices.map { "\"\($0.key)\"" }.joined(separator: ", ")
        guard let s = value.stringValue, let match = choices.first(where: { $0.key == s }) else {
            throw invalid(key, "one of \(list)")
        }
        return match.value
    }

    public func requiredChoice<T>(_ key: String, _ choices: KeyValuePairs<String, T>) throws -> T {
        guard has(key) else { throw missing(key, "one of " + choices.map { "\"\($0.key)\"" }.joined(separator: ", ")) }
        return try choice(key, choices)!
    }

    // MARK: Shared arguments

    /// The optional `document` id (an integer from `list_documents`).
    public func document() throws -> DocumentID? {
        try int("document", in: 1...Int.max).map(DocumentID.init(raw:))
    }

    static func format(_ d: Double) -> String {
        d == d.rounded() && abs(d) < 1e15 ? String(Int(d)) : String(d)
    }
}
