//
//  JSONStrictParser.swift
//  TTBDebugPlus
//
//  Strict RFC 8259 parser over UTF-8 bytes. One grammar for validate,
//  format, minify and node count, so Swift agrees with JS `JSON.parse`
//  (no trailing commas, no comments) and reports the exact error offset.
//
//  Format/minify copy string and number tokens byte-for-byte, so key order,
//  `1.0`, `"a/b"` and escapes stay exactly as the user wrote them.
//

import Foundation

// MARK: - Public types

struct JSONSyntaxError: Error, Equatable, Sendable {
    /// UTF-8 byte offset into the source text.
    let offset: Int
    let message: String
}

enum JSONLayout: Equatable, Sendable {
    case none
    case minified
    case pretty(indent: Int)
}

struct JSONStrictParseResult: Sendable {
    let output: String
    let nodeCount: Int
}

// MARK: - Parser

struct JSONStrictParser {
    /// Deliberate cap: the parser is recursive, and the web tree is unusable far
    /// before this depth. Deeper input gets a clear error instead of a crash.
    static let maxDepth = 512

    private let bytes: [UInt8]
    private let layout: JSONLayout
    private let sortKeys: Bool
    private let emits: Bool
    private let indentUnit: [UInt8]
    private var index = 0
    private var out: [UInt8] = []
    private var nodeCount = 0

    private init(bytes: [UInt8], layout: JSONLayout, sortKeys: Bool) {
        self.bytes = bytes
        self.layout = layout
        self.sortKeys = sortKeys
        self.emits = layout != .none
        if case .pretty(let n) = layout {
            indentUnit = Array(repeating: UInt8(ascii: " "), count: max(1, min(n, 8)))
        } else {
            indentUnit = []
        }
        if emits { out.reserveCapacity(bytes.count) }
    }

    /// Parse `text`; on success returns the re-laid-out text (empty for `.none`) and node count.
    static func parse(
        _ text: String,
        layout: JSONLayout = .none,
        sortKeys: Bool = false
    ) -> Result<JSONStrictParseResult, JSONSyntaxError> {
        var parser = JSONStrictParser(bytes: Array(text.utf8), layout: layout, sortKeys: sortKeys)
        do {
            try parser.parseDocument()
            let output = parser.emits ? String(decoding: parser.out, as: UTF8.self) : ""
            return .success(JSONStrictParseResult(output: output, nodeCount: parser.nodeCount))
        } catch let error as JSONSyntaxError {
            return .failure(error)
        } catch {
            return .failure(JSONSyntaxError(offset: 0, message: "\(error)"))
        }
    }

    // MARK: Document

    private mutating func parseDocument() throws {
        // JS `JSON.parse` rejects a BOM too; say so instead of a vague error.
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) {
            throw fail("Remove the byte-order mark (BOM) at the start of the text.")
        }
        skipWhitespace()
        guard index < bytes.count else { throw fail("Unexpected end of JSON — no value found.") }
        try parseValue(depth: 0, level: 0)
        skipWhitespace()
        if index < bytes.count {
            throw fail("Unexpected content after the JSON value. Wrap multiple values in an array `[ ]`.")
        }
    }

    // MARK: Values

    private mutating func parseValue(depth: Int, level: Int) throws {
        guard depth < Self.maxDepth else { throw fail("Nesting deeper than \(Self.maxDepth) levels.") }
        guard let byte = peek() else { throw fail("Unexpected end of JSON — a value is missing.") }
        switch byte {
        case UInt8(ascii: "{"): try parseObject(depth: depth, level: level)
        case UInt8(ascii: "["): try parseArray(depth: depth, level: level)
        case UInt8(ascii: "\""): nodeCount += 1; try parseString()
        case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"): nodeCount += 1; try parseNumber()
        case UInt8(ascii: "t"): nodeCount += 1; try parseLiteral("true")
        case UInt8(ascii: "f"): nodeCount += 1; try parseLiteral("false")
        case UInt8(ascii: "n"): nodeCount += 1; try parseLiteral("null")
        default: throw unexpected(byte, expecting: "a value")
        }
    }

    private mutating func parseObject(depth: Int, level: Int) throws {
        nodeCount += 1
        index += 1 // {
        skipWhitespace()
        if peek() == UInt8(ascii: "}") {
            index += 1
            write("{}")
            return
        }
        var members: [(key: [UInt8], value: [UInt8])] = []
        let collect = emits && sortKeys
        write("{")
        var first = true
        while true {
            skipWhitespace()
            guard let byte = peek() else { throw fail("Unexpected end of JSON — a closing `}` is missing.") }
            if byte == UInt8(ascii: "}") && !first {
                throw fail("Trailing comma before `}` — remove the last comma.")
            }
            guard byte == UInt8(ascii: "\"") else {
                if byte == UInt8(ascii: "'") { throw fail("Object keys must use double quotes, not single quotes.") }
                throw fail("Expected a double-quoted property name.")
            }
            if collect {
                var buffer: [UInt8] = []
                swap(&buffer, &out)
                try parseString()
                let key = out
                try parseColon()
                out = [] // colon is re-emitted when the sorted members are written
                try parseValue(depth: depth + 1, level: level + 1)
                members.append((key, out))
                swap(&buffer, &out)
            } else {
                if !first { write(",") }
                newline(level + 1)
                try parseString()
                try parseColon()
                try parseValue(depth: depth + 1, level: level + 1)
            }
            first = false
            skipWhitespace()
            guard let next = peek() else { throw fail("Unexpected end of JSON — a closing `}` is missing.") }
            if next == UInt8(ascii: ",") { index += 1; continue }
            if next == UInt8(ascii: "}") { index += 1; break }
            throw fail("Expected `,` or `}` after a property value — a comma may be missing.")
        }
        if collect {
            // Compare decoded names (no quotes, escapes resolved), like `.sortedKeys`.
            let decoded = members.map { member -> String in
                (try? JSONDecoder().decode(String.self, from: Data(member.key)))
                    ?? String(decoding: member.key, as: UTF8.self)
            }
            members = members.indices
                .sorted { decoded[$0] < decoded[$1] }
                .map { members[$0] }
            for (offset, member) in members.enumerated() {
                if offset > 0 { write(",") }
                newline(level + 1)
                out.append(contentsOf: member.key)
                writeColon()
                out.append(contentsOf: member.value)
            }
        }
        newline(level)
        write("}")
    }

    private mutating func parseColon() throws {
        skipWhitespace()
        guard peek() == UInt8(ascii: ":") else {
            throw fail(peek() == nil ? "Unexpected end of JSON — expected `:`." : "Expected `:` after the property name.")
        }
        index += 1
        writeColon()
        skipWhitespace()
    }

    private mutating func parseArray(depth: Int, level: Int) throws {
        nodeCount += 1
        index += 1 // [
        skipWhitespace()
        if peek() == UInt8(ascii: "]") {
            index += 1
            write("[]")
            return
        }
        write("[")
        var first = true
        while true {
            skipWhitespace()
            if peek() == UInt8(ascii: "]") && !first {
                throw fail("Trailing comma before `]` — remove the last comma.")
            }
            if !first { write(",") }
            newline(level + 1)
            try parseValue(depth: depth + 1, level: level + 1)
            first = false
            skipWhitespace()
            guard let next = peek() else { throw fail("Unexpected end of JSON — a closing `]` is missing.") }
            if next == UInt8(ascii: ",") { index += 1; continue }
            if next == UInt8(ascii: "]") { index += 1; break }
            throw fail("Expected `,` or `]` after an array element — a comma may be missing.")
        }
        newline(level)
        write("]")
    }

    // MARK: Tokens (copied verbatim)

    private mutating func parseString() throws {
        let start = index
        index += 1 // opening quote
        while index < bytes.count {
            let byte = bytes[index]
            if byte == UInt8(ascii: "\"") {
                index += 1
                copy(from: start)
                return
            }
            if byte == UInt8(ascii: "\\") {
                index += 1
                guard let esc = peek() else { break }
                switch esc {
                case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"),
                     UInt8(ascii: "b"), UInt8(ascii: "f"), UInt8(ascii: "n"),
                     UInt8(ascii: "r"), UInt8(ascii: "t"):
                    index += 1
                case UInt8(ascii: "u"):
                    index += 1
                    for _ in 0..<4 {
                        guard let hex = peek(), Self.isHex(hex) else {
                            throw fail("Invalid `\\u` escape — expected 4 hex digits.")
                        }
                        index += 1
                    }
                default:
                    index -= 1
                    throw fail("Invalid escape sequence. Use `\\\\`, `\\\"`, `\\n`, `\\t` or `\\uXXXX`.")
                }
                continue
            }
            if byte < 0x20 {
                throw fail(byte == 0x0A
                    ? "Unterminated string — a closing `\"` is missing on this line."
                    : "Control character inside a string — escape it (`\\n`, `\\t`).")
            }
            index += 1
        }
        index = start
        throw fail("Unterminated string — a closing `\"` is missing.")
    }

    private mutating func parseNumber() throws {
        let start = index
        if peek() == UInt8(ascii: "-") { index += 1 }
        guard let lead = peek(), Self.isDigit(lead) else { throw fail("Invalid number — a digit is expected after `-`.") }
        index += 1
        if lead == UInt8(ascii: "0"), let next = peek(), Self.isDigit(next) {
            throw fail("Invalid number — leading zeros are not allowed.")
        }
        skipDigits()
        if peek() == UInt8(ascii: ".") {
            index += 1
            guard let d = peek(), Self.isDigit(d) else { throw fail("Invalid number — digits are expected after `.`.") }
            skipDigits()
        }
        if let e = peek(), e == UInt8(ascii: "e") || e == UInt8(ascii: "E") {
            index += 1
            if let sign = peek(), sign == UInt8(ascii: "+") || sign == UInt8(ascii: "-") { index += 1 }
            guard let d = peek(), Self.isDigit(d) else { throw fail("Invalid number — the exponent has no digits.") }
            skipDigits()
        }
        copy(from: start)
    }

    private mutating func parseLiteral(_ word: StaticString) throws {
        let start = index
        let expected = word.withUTF8Buffer { Array($0) }
        for byte in expected {
            guard peek() == byte else {
                index = start
                throw fail("Invalid literal — expected `\(word)`. Use lowercase `true`, `false` or `null`.")
            }
            index += 1
        }
        copy(from: start)
    }

    // MARK: Errors

    private func fail(_ message: String) -> JSONSyntaxError {
        JSONSyntaxError(offset: index, message: message)
    }

    private func unexpected(_ byte: UInt8, expecting what: String) -> JSONSyntaxError {
        switch byte {
        case UInt8(ascii: "'"):
            return fail("Strings must use double quotes, not single quotes.")
        case UInt8(ascii: "/"):
            return fail("Comments are not allowed in JSON.")
        case UInt8(ascii: "}"), UInt8(ascii: "]"):
            return fail("Expected \(what) before `\(Character(Unicode.Scalar(byte)))`.")
        case UInt8(ascii: ","):
            return fail("Expected \(what) — found an extra comma.")
        default:
            if Self.isLetter(byte) {
                return fail("Unexpected word — strings need double quotes; literals are `true`, `false`, `null`.")
            }
            return fail("Unexpected character — expected \(what).")
        }
    }

    // MARK: Scanning helpers

    private func peek() -> UInt8? {
        index < bytes.count ? bytes[index] : nil
    }

    private mutating func skipWhitespace() {
        while index < bytes.count {
            switch bytes[index] {
            case 0x20, 0x09, 0x0A, 0x0D: index += 1
            default: return
            }
        }
    }

    private mutating func skipDigits() {
        while let byte = peek(), Self.isDigit(byte) { index += 1 }
    }

    private static func isDigit(_ b: UInt8) -> Bool { b >= 0x30 && b <= 0x39 }
    private static func isHex(_ b: UInt8) -> Bool {
        isDigit(b) || (b >= 0x41 && b <= 0x46) || (b >= 0x61 && b <= 0x66)
    }
    private static func isLetter(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
    }

    // MARK: Output helpers

    private mutating func copy(from start: Int) {
        guard emits else { return }
        out.append(contentsOf: bytes[start..<index])
    }

    private mutating func write(_ text: StaticString) {
        guard emits else { return }
        text.withUTF8Buffer { out.append(contentsOf: $0) }
    }

    private mutating func writeColon() {
        guard emits else { return }
        if case .pretty = layout {
            write(": ")
        } else {
            write(":")
        }
    }

    private mutating func newline(_ level: Int) {
        guard case .pretty = layout else { return }
        out.append(0x0A)
        for _ in 0..<level { out.append(contentsOf: indentUnit) }
    }
}

// MARK: - Position mapping

enum JSONSourcePosition {
    /// 1-based line and UTF-16 column (matches Ace / NSTextView) for a UTF-8 byte offset.
    static func lineColumn(in text: String, byteOffset: Int) -> (line: Int, column: Int) {
        let utf8 = Array(text.utf8)
        let offset = max(0, min(byteOffset, utf8.count))
        var line = 1
        var lineStart = 0
        for i in 0..<offset where isLineBreak(utf8, at: i) {
            line += 1
            lineStart = i + 1
        }
        let prefix = String(decoding: utf8[lineStart..<offset], as: UTF8.self)
        return (line, prefix.utf16.count + 1)
    }

    /// `\n`, or a `\r` not followed by `\n` (old Mac line ending; Ace counts it as a break).
    private static func isLineBreak(_ utf8: [UInt8], at i: Int) -> Bool {
        if utf8[i] == 0x0A { return true }
        return utf8[i] == 0x0D && (i + 1 >= utf8.count || utf8[i + 1] != 0x0A)
    }

    /// Single-line snippet around the offset with `⟶` marking the error spot.
    static func excerpt(in text: String, byteOffset: Int, radius: Int = 20) -> String {
        let utf8 = Array(text.utf8)
        let offset = max(0, min(byteOffset, utf8.count))
        var lineStart = offset
        while lineStart > 0 && utf8[lineStart - 1] != 0x0A && utf8[lineStart - 1] != 0x0D { lineStart -= 1 }
        var lineEnd = offset
        while lineEnd < utf8.count && utf8[lineEnd] != 0x0A && utf8[lineEnd] != 0x0D { lineEnd += 1 }

        let before = Array(String(decoding: utf8[lineStart..<offset], as: UTF8.self))
        let after = Array(String(decoding: utf8[offset..<lineEnd], as: UTF8.self))
        let head = before.suffix(radius)
        let tail = after.prefix(radius)
        var snippet = (before.count > radius ? "…" : "") + String(head)
        snippet += "⟶" + String(tail) + (after.count > radius ? "…" : "")
        return snippet
            .replacingOccurrences(of: "\t", with: " ")
            .replacingOccurrences(of: "\r", with: "")
            .trimmingCharacters(in: .whitespaces)
    }
}
