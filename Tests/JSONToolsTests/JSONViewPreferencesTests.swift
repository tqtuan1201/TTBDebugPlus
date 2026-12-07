//
//  JSONViewPreferencesTests.swift
//  JSONToolsTests
//
//  F1.7 / F1.8: font size clamping and layout fallback.
//

import XCTest
@testable import JSONTools

final class JSONViewPreferencesTests: XCTestCase {

    func testFontSizeClamp() {
        XCTAssertEqual(JSONViewFontSize.clamped(0), 14)   // missing key
        XCTAssertEqual(JSONViewFontSize.clamped(3), 10)
        XCTAssertEqual(JSONViewFontSize.clamped(99), 24)
        XCTAssertEqual(JSONViewFontSize.clamped(-5), 10)
        XCTAssertEqual(JSONViewFontSize.clamped(17), 17)
    }

    func testFontSizeStepStaysInRange() {
        XCTAssertEqual(JSONViewFontSize.step(24, by: 1), 24)
        XCTAssertEqual(JSONViewFontSize.step(10, by: -1), 10)
        XCTAssertEqual(JSONViewFontSize.step(14, by: 1), 15)
        XCTAssertEqual(JSONViewFontSize.step(40, by: -1), 23)
    }

    func testLayoutFallbackAndRawValues() {
        XCTAssertEqual(JSONPaneLayout(stored: nil), .split)
        XCTAssertEqual(JSONPaneLayout(stored: "bogus"), .split)
        XCTAssertEqual(JSONPaneLayout(stored: "left"), .codeOnly)
        XCTAssertEqual(JSONPaneLayout(stored: "right"), .treeOnly)
        // Raw values are the strings TTBridge.setLayout accepts.
        XCTAssertEqual(JSONPaneLayout.allCases.map(\.rawValue), ["split", "left", "right"])
    }
}
