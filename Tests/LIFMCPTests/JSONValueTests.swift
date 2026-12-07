import Foundation
import XCTest
@testable import LIFMCP

final class JSONValueTests: XCTestCase {
    private func parse(_ s: String) throws -> JSONValue { try JSONValue(parsing: Data(s.utf8)) }
    private func text(_ v: JSONValue) -> String { String(decoding: v.serialized(), as: UTF8.self) }

    func testParsesAllKinds() throws {
        let v = try parse(#" { "a": [1, -2, 3.5, 1e3, true, false, null], "b": "x" } "#)
        XCTAssertEqual(v, ["a": [1, -2, 3.5, 1000.0, true, false, nil], "b": "x"])
    }

    func testIntegersStayIntegers() throws {
        XCTAssertEqual(try parse("42"), .int(42))
        XCTAssertEqual(try parse("-0"), .int(0))
        XCTAssertEqual(try parse("4.0"), .double(4))
        XCTAssertEqual(text(.int(7)), "7")
        XCTAssertEqual(text(.double(2)), "2")
        XCTAssertEqual(text(.double(0.25)), "0.25")
        XCTAssertEqual(text(.double(.nan)), "null")
    }

    func testSerialisationIsSortedAndCompact() {
        XCTAssertEqual(text(["b": 1, "a": [true, nil]]), #"{"a":[true,null],"b":1}"#)
    }

    func testStringEscapesRoundTrip() throws {
        let s = "quote\" back\\ nl\n tab\t ctl\u{01} é 😀 /"
        let encoded = text(.string(s))
        XCTAssertTrue(encoded.contains(#"\u0001"#))
        XCTAssertEqual(try parse(encoded), .string(s))
        XCTAssertEqual(try parse(#""\u00e9\ud83d\ude00\/\b\f""#), .string("é😀/\u{08}\u{0C}"))
        XCTAssertEqual(try parse(#""\ud83d""#), .string("\u{FFFD}"), "lone surrogate → U+FFFD")
    }

    func testRejectsMalformedInput() {
        for bad in ["", "{", "[1,]", "{\"a\" 1}", "01", "1.", "-", "tru", "\"a", "\"\u{01}\"", "[] []", "{1:2}", "\"\\x\""] {
            XCTAssertThrowsError(try parse(bad), bad)
        }
    }

    func testDepthLimit() {
        let deep = String(repeating: "[", count: 10_000) + String(repeating: "]", count: 10_000)
        XCTAssertThrowsError(try parse(deep))
        let ok = String(repeating: "[", count: 100) + String(repeating: "]", count: 100)
        XCTAssertNoThrow(try parse(ok))
    }

    func testAccessors() throws {
        let v: JSONValue = ["n": 3, "d": 2.0, "s": "x", "a": [1]]
        XCTAssertEqual(v["n"]?.intValue, 3)
        XCTAssertEqual(v["d"]?.intValue, 2)
        XCTAssertEqual(v["n"]?.doubleValue, 3)
        XCTAssertEqual(v["s"]?.stringValue, "x")
        XCTAssertEqual(v["a"]?[0], 1)
        XCTAssertNil(v["missing"])
    }

    func testCodableInterop() throws {
        struct State: Codable, Equatable { var z: Int; var name: String; var visible: [Bool]; var gamma: Double }
        let s = State(z: 3, name: "C1", visible: [true, false], gamma: 0.5)
        let v = try JSONValue(encoding: s)
        XCTAssertEqual(v["z"], 3)
        XCTAssertEqual(v["gamma"], 0.5)
        XCTAssertEqual(try JSONDecoder().decode(State.self, from: v.serialized()), s)
        let viaCodable = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"a":[1,true,null,"s",1.5]}"#.utf8))
        XCTAssertEqual(viaCodable, ["a": [1, true, nil, "s", 1.5]])
        XCTAssertEqual(try JSONValue(parsing: JSONEncoder().encode(viaCodable)), viaCodable)
    }
}
