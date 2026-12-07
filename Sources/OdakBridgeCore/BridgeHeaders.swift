import Foundation
import LIFMCP

/// The transport headers `odak-mcp` adds to each forwarded message, as Odak's HTTP server requires them
/// (MCP Streamable HTTP, 2026-07-28 and the legacy initialize-based revisions).
///
/// - `Accept: application/json, text/event-stream` and `Content-Type: application/json` on every POST.
/// - `Mcp-Method`: the message's `method`, on every message.
/// - `MCP-Protocol-Version`:
///   - modern messages: `params._meta["io.modelcontextprotocol/protocolVersion"]` (the header must equal it);
///   - legacy messages (no `_meta` version): the version negotiated by `initialize` (remembered by the
///     bridge from the response), once there is one;
///   - none for `initialize` itself, and none before a negotiation (the server then assumes 2025-03-26).
/// - `Mcp-Name` for `tools/call` and `prompts/get` (`params.name`) and `resources/read` (`params.uri`):
///   the value as is when it is printable ASCII without surrounding spaces, otherwise Base64-sentinel encoded
///   (`=?base64?<UTF-8 Base64>?=`).
public enum BridgeHeaders {
    public static let protocolVersionMetaKey = "io.modelcontextprotocol/protocolVersion"
    public static let accept = "application/json, text/event-stream"

    /// Methods whose `Mcp-Name` header carries a `params` field.
    public static let namedMethods: [String: String] = [
        "tools/call": "name",
        "resources/read": "uri",
        "prompts/get": "name",
    ]

    /// The protocol version a modern message declares in `params._meta`, if any.
    public static func modernVersion(of message: JSONValue) -> String? {
        message["params"]?["_meta"]?[protocolVersionMetaKey]?.stringValue
    }

    /// The headers for one message. `negotiatedVersion` is the legacy version `initialize` agreed on, if any.
    public static func headers(for message: JSONValue, negotiatedVersion: String?) -> [String: String] {
        var headers = [
            "Content-Type": "application/json",
            "Accept": accept,
        ]
        let method = message["method"]?.stringValue
        if let method { headers["Mcp-Method"] = method }
        if let version = modernVersion(of: message) {
            headers["MCP-Protocol-Version"] = version
        } else if method != "initialize", let negotiatedVersion {
            headers["MCP-Protocol-Version"] = negotiatedVersion
        }
        if let method, let field = namedMethods[method], let name = message["params"]?[field]?.stringValue {
            headers["Mcp-Name"] = encodeName(name)
        }
        return headers
    }

    /// A header-safe `Mcp-Name`: printable ASCII as is; anything else, leading or trailing white space, or a
    /// value that itself looks like the sentinel, as `=?base64?…?=`.
    public static func encodeName(_ name: String) -> String {
        let printable = name.unicodeScalars.allSatisfy { (0x20...0x7E).contains($0.value) }
        let padded = name.first == " " || name.last == " "
        let looksEncoded = name.hasPrefix("=?base64?") && name.hasSuffix("?=")
        if printable && !padded && !looksEncoded { return name }
        return "=?base64?" + Data(name.utf8).base64EncodedString() + "?="
    }
}
