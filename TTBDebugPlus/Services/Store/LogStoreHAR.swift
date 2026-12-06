//
//  LogStoreHAR.swift
//  DebugCore — PRD AC-21: HAR 1.2 built from `Wire.APILog` rows read out of LogStore
//
//  Same mapping as the app's `HARExporter` (method, url, headers, query, postData, status,
//  content, timings), without AppKit, so it runs in `swift test`. Two differences on purpose:
//  headers are sorted by name (stable output), and a body that is not UTF-8 is written as
//  base64 with `encoding: "base64"` (HAR 1.2 §content) instead of being lost.
//

import Foundation

enum LogStoreHAR {
    struct Root: Codable, Equatable { var log: Log }
    struct Log: Codable, Equatable { var version: String; var creator: Creator; var entries: [Entry] }
    struct Creator: Codable, Equatable { var name: String; var version: String }

    struct Entry: Codable, Equatable {
        var startedDateTime: String
        var time: Double
        var request: Request
        var response: Response
        var cache: Cache
        var timings: Timings
    }

    struct Request: Codable, Equatable {
        var method: String
        var url: String
        var httpVersion: String
        var headers: [Header]
        var queryString: [Header]
        var postData: PostData?
        var headersSize: Int
        var bodySize: Int
    }

    struct Response: Codable, Equatable {
        var status: Int
        var statusText: String
        var httpVersion: String
        var headers: [Header]
        var content: Content
        var redirectURL: String
        var headersSize: Int
        var bodySize: Int
    }

    struct Header: Codable, Equatable { var name: String; var value: String }
    struct PostData: Codable, Equatable { var mimeType: String; var text: String }
    struct Content: Codable, Equatable { var size: Int; var mimeType: String; var text: String; var encoding: String? }
    struct Cache: Codable, Equatable {}
    struct Timings: Codable, Equatable { var send: Double; var wait: Double; var receive: Double }

    /// What replaces an `Authorization` / `Cookie` / `Set-Cookie` value when masking is on.
    static let maskedValue = "[STRIPPED]"
    static let maskedHeaders: Set<String> = ["authorization", "proxy-authorization", "cookie", "set-cookie"]

    static func document(from logs: [Wire.APILog], creatorName: String, creatorVersion: String,
                         maskAuthorization: Bool = false) -> Data {
        let root = Root(log: Log(version: "1.2", creator: Creator(name: creatorName, version: creatorVersion),
                                 entries: logs.map { entry(maskAuthorization ? masked($0) : $0) }))
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? enc.encode(root)) ?? Data("{}".utf8)
    }

    static func entry(_ a: Wire.APILog) -> Entry {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let started = iso.string(from: Date(timeIntervalSince1970: Double(a.ts) / 1000))
        let duration = Double(a.durationMs ?? 0)
        let reqHeaders = headers(a.reqHeaders)
        let resHeaders = headers(a.resHeaders ?? [:])
        let status = a.status ?? 0
        let (resText, resEncoding) = text(a.resBody)
        let resSize = a.fullSize ?? a.resBody?.count ?? 0

        return Entry(
            startedDateTime: started,
            time: duration,
            request: Request(
                method: a.method.uppercased(), url: a.url, httpVersion: "HTTP/1.1",
                headers: reqHeaders, queryString: query(a.url),
                postData: (a.reqBody?.isEmpty ?? true) ? nil
                    : PostData(mimeType: header("content-type", in: a.reqHeaders) ?? "application/json",
                               text: text(a.reqBody).0),
                headersSize: -1, bodySize: a.reqBody?.count ?? 0),
            response: Response(
                status: status,
                statusText: status > 0 ? HTTPURLResponse.localizedString(forStatusCode: status) : (a.error ?? ""),
                httpVersion: "HTTP/1.1", headers: resHeaders,
                content: Content(size: resSize,
                                 mimeType: header("content-type", in: a.resHeaders ?? [:]) ?? "application/json",
                                 text: resText, encoding: resEncoding),
                redirectURL: "", headersSize: -1, bodySize: resSize),
            cache: Cache(),
            timings: Timings(send: 0, wait: duration, receive: 0))
    }

    /// The log with credential headers (request and response) replaced by `maskedValue`.
    static func masked(_ a: Wire.APILog) -> Wire.APILog {
        func mask(_ h: [String: String]) -> [String: String] {
            Dictionary(uniqueKeysWithValues: h.map { maskedHeaders.contains($0.key.lowercased()) ? ($0.key, maskedValue) : ($0.key, $0.value) })
        }
        var m = a
        m.reqHeaders = mask(a.reqHeaders)
        m.resHeaders = a.resHeaders.map(mask)
        return m
    }

    private static func headers(_ h: [String: String]) -> [Header] {
        h.map { Header(name: $0.key, value: $0.value) }.sorted { ($0.name, $0.value) < ($1.name, $1.value) }
    }

    private static func header(_ name: String, in h: [String: String]) -> String? {
        h.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    private static func query(_ url: String) -> [Header] {
        (URLComponents(string: url)?.queryItems ?? []).map { Header(name: $0.name, value: $0.value ?? "") }
    }

    private static func text(_ body: Data?) -> (String, String?) {
        guard let body, !body.isEmpty else { return ("", nil) }
        if let s = String(data: body, encoding: .utf8) { return (s, nil) }
        return (body.base64EncodedString(), "base64")
    }
}
