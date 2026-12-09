import XCTest
import LIFKit

/// Final review core I3: the version written into every analysis is the app's version.
final class VersionTests: XCTestCase {
    func testVersionMatchesInfoPlist() throws {
        let plist = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/Info.plist")
        let text = try String(contentsOf: plist, encoding: .utf8)
        let pattern = #"<key>CFBundleShortVersionString</key>\s*<string>([^<]*)</string>"#
        let regex = try NSRegularExpression(pattern: pattern)
        let match = try XCTUnwrap(regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)))
        let range = try XCTUnwrap(Range(match.range(at: 1), in: text))
        XCTAssertEqual(LIFKit.version, String(text[range]),
                       "LIFKit.version and Info.plist's CFBundleShortVersionString must name the same version")
    }
}
