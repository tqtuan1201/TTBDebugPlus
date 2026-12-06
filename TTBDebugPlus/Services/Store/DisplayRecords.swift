//
//  DisplayRecords.swift
//  DebugCore — D3: what the Console / Network / Performance / Screen views show.
//
//  The views were written against the old JSON payloads. These are the same shapes, made
//  from Wire v1 records (live, on `SessionController.onRecord`) or LogStore events (history),
//  so the views keep their filtering and formatting code. Times are milliseconds since 1970.
//

import Foundation

/// One HTTP exchange (from `Wire.APILog`).
struct APIRecord: Equatable, Hashable, Sendable {
    let id: String
    let timestamp: TimeInterval
    let method: String
    let url: String
    /// 0 while there is no response (error or pending).
    let statusCode: Int
    let requestHeaders: [String: String]
    let requestBody: String
    let responseHeaders: [String: String]
    let responseBody: String
    let durationMs: Double
    let sizeBytes: Int
    var error: String? = nil
    var truncated: Bool = false

    init(id: String, timestamp: TimeInterval, method: String, url: String, statusCode: Int,
         requestHeaders: [String: String], requestBody: String, responseHeaders: [String: String],
         responseBody: String, durationMs: Double, sizeBytes: Int, error: String? = nil, truncated: Bool = false) {
        self.id = id
        self.timestamp = timestamp
        self.method = method
        self.url = url
        self.statusCode = statusCode
        self.requestHeaders = requestHeaders
        self.requestBody = requestBody
        self.responseHeaders = responseHeaders
        self.responseBody = responseBody
        self.durationMs = durationMs
        self.sizeBytes = sizeBytes
        self.error = error
        self.truncated = truncated
    }

    init(_ a: Wire.APILog) {
        self.init(id: a.id.uuidString, timestamp: TimeInterval(a.ts), method: a.method.uppercased(), url: a.url,
                  statusCode: a.status ?? 0, requestHeaders: a.reqHeaders, requestBody: Self.text(a.reqBody),
                  responseHeaders: a.resHeaders ?? [:], responseBody: Self.text(a.resBody),
                  durationMs: Double(a.durationMs ?? 0), sizeBytes: a.fullSize ?? a.resBody?.count ?? 0,
                  error: a.error, truncated: a.truncated)
    }

    /// UTF-8 text, or a note with the size when the body is binary.
    static func text(_ body: Data?) -> String {
        guard let body, !body.isEmpty else { return "" }
        return String(data: body, encoding: .utf8) ?? "<\(body.count) bytes, binary>"
    }
}

/// One console line (from `Wire.ConsoleRecord`).
struct ConsoleLine: Equatable, Hashable, Sendable {
    /// "<session>-<seq>": stable across replay, so a replayed line is not shown twice.
    let id: String
    let timestamp: TimeInterval
    /// "debug", "info", "notice", "warning", "error" or "fault".
    let level: String
    let subsystem: String
    let message: String
    let payload: String?
    let sourceFile: String?
    let sourceLine: Int?
    let threadId: String?

    init(id: String, timestamp: TimeInterval, level: String, subsystem: String, message: String,
         payload: String? = nil, sourceFile: String? = nil, sourceLine: Int? = nil, threadId: String? = nil) {
        self.id = id
        self.timestamp = timestamp
        self.level = level
        self.subsystem = subsystem
        self.message = message
        self.payload = payload
        self.sourceFile = sourceFile
        self.sourceLine = sourceLine
        self.threadId = threadId
    }

    /// `index` is the line's place in its record's batch: line 0 keeps the id "<session>-<seq>",
    /// later lines get "<session>-<seq>-<index>".
    init(_ c: Wire.ConsoleRecord, sessionId: UUID, seq: UInt64, index: Int = 0) {
        let sub = [c.subsystem, c.category].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · ")
        let id = index == 0 ? "\(sessionId.uuidString)-\(seq)" : "\(sessionId.uuidString)-\(seq)-\(index)"
        self.init(id: id, timestamp: TimeInterval(c.ts), level: c.level.rawValue,
                  subsystem: sub, message: c.message, sourceFile: c.file, sourceLine: c.line)
    }
}

/// One performance sample (from `Wire.PerfMetrics`). The SDK sends CPU, memory, FPS and
/// threads; total memory, disk and network are not sent and stay 0 / nil.
struct PerfSample: Equatable, Sendable {
    let cpuUsage: Double
    let memoryUsedMB: Double
    let memoryTotalMB: Double
    let fps: Double?
    let threads: Int
    let diskUsedMB: Double?
    let networkBytesSent: Int?
    let networkBytesReceived: Int?
    let timestamp: TimeInterval

    init(_ p: Wire.PerfMetrics) {
        cpuUsage = p.cpu
        memoryUsedMB = Double(p.memMB)
        memoryTotalMB = 0
        fps = p.fps.map(Double.init)
        threads = p.threads
        diskUsedMB = nil
        networkBytesSent = nil
        networkBytesReceived = nil
        timestamp = TimeInterval(p.ts)
    }
}

/// One screenshot (from a `screenshotChunk`).
struct ScreenFrame: Equatable, Sendable {
    let id: UUID
    let jpeg: Data
    let width: Int
    let height: Int
    let timestamp: TimeInterval

    var orientation: String { width > height ? "landscape" : "portrait" }

    init(id: UUID, jpeg: Data, width: Int, height: Int, timestamp: TimeInterval) {
        self.id = id
        self.jpeg = jpeg
        self.width = width
        self.height = height
        self.timestamp = timestamp
    }

    /// nil when the chunk is too short.
    init?(chunk: Data, receivedAt ms: TimeInterval) {
        guard let (h, jpeg) = try? ScreenshotChunkHeader.decode(chunk), !jpeg.isEmpty else { return nil }
        self.init(id: h.id, jpeg: jpeg, width: Int(h.width), height: Int(h.height), timestamp: ms)
    }
}

/// A ring record, made into what the views show.
enum DisplayRecord: Equatable, Sendable {
    /// Every line of one `consoleLog` record (the SDK batches up to 50 ms of lines per record).
    case console([ConsoleLine])
    case api(APIRecord)
    case perf(PerfSample)
    case deviceInfo(Wire.DeviceInfo)

    /// nil for records the views do not show, or that do not decode.
    init?(_ r: DeviceLink.Record) {
        switch r.type {
        case .consoleLog:
            guard let batch = Wire.ConsoleRecord.batch(from: r.body), !batch.isEmpty else { return nil }
            self = .console(batch.enumerated().map { ConsoleLine($1, sessionId: r.sessionId, seq: r.seq, index: $0) })
        case .apiLog:
            guard let a = try? Wire.decode(Wire.APILog.self, from: r.body) else { return nil }
            self = .api(APIRecord(a))
        case .perfMetrics:
            guard let p = try? Wire.decode(Wire.PerfMetrics.self, from: r.body) else { return nil }
            self = .perf(PerfSample(p))
        case .deviceInfo:
            guard let d = try? Wire.decode(Wire.DeviceInfo.self, from: r.body) else { return nil }
            self = .deviceInfo(d)
        default:
            return nil
        }
    }

    /// A stored event (archive / history), same mapping as a live record.
    init?(_ e: LogStore.Event) {
        let type: WireType
        switch e.kind {
        case .console: type = .consoleLog
        case .api: type = .apiLog
        case .perf: type = .perfMetrics
        case .deviceInfo: type = .deviceInfo
        default: return nil
        }
        self.init(DeviceLink.Record(type: type, body: e.payload, sessionId: e.sessionId, seq: e.seq, isReplay: false))
    }
}

extension Wire.ConsoleRecord {
    /// A `consoleLog` body: an array of lines (PROTOCOL.md §type 0x10). A single object is
    /// also read, as one line. nil when the body is neither.
    static func batch(from body: Data) -> [Wire.ConsoleRecord]? {
        if let lines = try? Wire.decode([Wire.ConsoleRecord].self, from: body) { return lines }
        return (try? Wire.decode(Wire.ConsoleRecord.self, from: body)).map { [$0] }
    }
}
