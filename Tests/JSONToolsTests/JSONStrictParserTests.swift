//
//  JSONStrictParserTests.swift
//  JSONToolsTests
//
//  P0 (DT-JSON-002): exact error position (B1), token-preserving format (B2),
//  one strict grammar shared with JS `JSON.parse` (B4).
//

import XCTest
@testable import JSONTools

final class JSONStrictParserTests: XCTestCase {

    // MARK: - B1 error position

    func testErrorPositionMultiline() {
        let input = "{\n  \"a\": 1,\n  \"b\": tru\n}"
        let issue = JSONValidator.validate(input)
        XCTAssertEqual(issue?.line, 3)
        XCTAssertEqual(issue?.column, 8)
        XCTAssertTrue(issue?.excerpt.contains("⟶tru") ?? false, issue?.excerpt ?? "")
    }

    func testErrorColumnCountsUTF16NotBytes() {
        // "é" is 2 UTF-8 bytes but 1 UTF-16 unit; the error is the bare `x`.
        let input = #"{"é": x}"#
        let issue = JSONValidator.validate(input)
        XCTAssertEqual(issue?.line, 1)
        XCTAssertEqual(issue?.column, 7)
    }

    func testErrorNotAlwaysLineOne() {
        let input = String(repeating: "\n", count: 40) + "{\"a\" 1}"
        let issue = JSONValidator.validate(input)
        XCTAssertEqual(issue?.line, 41)
        XCTAssertTrue(issue?.message.contains(":") ?? false)
    }

    func testMissingCommaMessage() {
        let issue = JSONValidator.validate(#"{"a":1 "b":2}"#)
        XCTAssertEqual(issue?.column, 8)
        XCTAssertTrue(issue?.message.contains("comma") ?? false)
    }

    func testUnexpectedEOFMessage() {
        let issue = JSONValidator.validate(#"{"a":[1,2"#)
        XCTAssertTrue(issue?.message.contains("`]`") ?? false, issue?.message ?? "")
    }

    func testExcerptIsTrimmedToOneLine() {
        let long = String(repeating: "x", count: 100)
        let input = "{\"k\":\"\(long)\", oops}"
        let excerpt = JSONValidator.validate(input)?.excerpt ?? ""
        XCTAssertFalse(excerpt.contains("\n"))
        XCTAssertTrue(excerpt.hasPrefix("…"))
        XCTAssertLessThanOrEqual(excerpt.count, 45)
    }

    // MARK: - B4 same grammar as JSON.parse

    func testTrailingCommaIsInvalid() {
        XCTAssertFalse(JSONValidator.isValid(#"{"a":1,}"#))
        XCTAssertFalse(JSONValidator.isValid("[1,2,]"))
        XCTAssertTrue(JSONValidator.validate("[1,]")?.message.contains("Trailing comma") ?? false)
    }

    func testStrictRejections() {
        for bad in ["{'a':1}", "{a:1}", "[01]", "[1.]", "[.5]", "[1e]", "[True]", "[\"a\tb\"]",
                    "[\"\\x\"]", "// c\n{}", "{} {}", "[NaN]", "[\"\\u12G4\"]"] {
            XCTAssertFalse(JSONValidator.isValid(bad), bad)
        }
    }

    func testStrictAcceptances() {
        for good in ["0", "-0.5e+10", "\"x\"", "null", "[]", "{}", " {\"a\":[{}]} ",
                     #"{"u":"\u00e9\n\/"}"#, "[1E5, -1, 0.0]"] {
            XCTAssertTrue(JSONValidator.isValid(good), good)
        }
    }

    func testDeepNestingIsRejectedNotCrashing() {
        let deep = String(repeating: "[", count: 2_000) + String(repeating: "]", count: 2_000)
        XCTAssertFalse(JSONValidator.isValid(deep))
    }

    // MARK: - B2 token-preserving format

    func testPrettyKeepsKeyOrderAndLiterals() {
        let input = #"{"z":1.0,"a":"a/b","m":[1e3,"\u00e9"]}"#
        let pretty = JSONFormatter.prettyPrint(input, indentation: 2)
        let expected = """
        {
          "z": 1.0,
          "a": "a/b",
          "m": [
            1e3,
            "\\u00e9"
          ]
        }
        """
        XCTAssertEqual(pretty, expected)
    }

    func testPrettyIndentFour() {
        let pretty = JSONFormatter.prettyPrint(#"{"a":{"b":[]}}"#, indentation: 4)
        XCTAssertEqual(pretty, "{\n    \"a\": {\n        \"b\": []\n    }\n}")
    }

    func testSortKeysOptIn() {
        let input = #"{"b":{"y":1,"x":2},"a":0}"#
        XCTAssertEqual(JSONFormatter.minify(input), input)
        XCTAssertEqual(JSONFormatter.minify(input, sortKeys: true), #"{"a":0,"b":{"x":2,"y":1}}"#)
        XCTAssertEqual(
            JSONFormatter.prettyPrint(input, indentation: 2, sortKeys: true),
            "{\n  \"a\": 0,\n  \"b\": {\n    \"x\": 2,\n    \"y\": 1\n  }\n}"
        )
    }

    func testSortKeysUsesDecodedNames() {
        XCTAssertEqual(JSONFormatter.minify(#"{"a b":2,"a":1}"#, sortKeys: true), #"{"a":1,"a b":2}"#)
        XCTAssertEqual(JSONFormatter.minify(#"{"c":1,"\u0062":2}"#, sortKeys: true), #"{"\u0062":2,"c":1}"#)
    }

    func testBOMRejectedLikeJSONParse() {
        let issue = JSONValidator.validate("\u{FEFF}{}")
        XCTAssertTrue(issue?.message.contains("BOM") ?? false, issue?.message ?? "nil")
    }

    func testLoneCarriageReturnCountsAsLine() {
        let issue = JSONValidator.validate("{\r\"a\":1,\r\"b\":}")
        XCTAssertEqual(issue?.line, 3)
        XCTAssertEqual(issue?.column, 5)
        let crlf = JSONValidator.validate("{\r\n\"b\":}")
        XCTAssertEqual(crlf?.line, 2)
    }

    func testMinifyPreservesLiterals() {
        let input = "{\n  \"price\": 10.50,\n  \"path\": \"a/b\",\n  \"s\": \"x y\"\n}"
        XCTAssertEqual(JSONFormatter.minify(input), #"{"price":10.50,"path":"a/b","s":"x y"}"#)
    }

    func testFormatInvalidReturnsNil() {
        XCTAssertNil(JSONFormatter.prettyPrint("{\"a\":1,}"))
        XCTAssertNil(JSONFormatter.minify(""))
    }

    func testRoundTripPrettyThenMinify() {
        let input = #"{"a":[1,{"b":null}],"c":"d"}"#
        let pretty = JSONFormatter.prettyPrint(input) ?? ""
        XCTAssertEqual(JSONFormatter.minify(pretty), input)
    }

    func testCountNodesExact() {
        XCTAssertEqual(JSONFormatter.countNodes(#"{"a":[1,2],"b":{"c":3}}"#), 6)
        XCTAssertEqual(JSONFormatter.countNodes("{bad"), 0)
    }
}
