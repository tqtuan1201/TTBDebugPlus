//
//  DisplayRecordsTests.swift
//  DebugCoreTests — D3: Wire records → what the views show; HAR masking and multi-session
//  export read from LogStore (AC-21); an opened archive gives the same display records.
//

import Foundation
import XCTest
@testable import DebugCore

final class DisplayRecordsTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("DisplayRecordsTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func apiLog(_ url: String, ts: Int64, headers: [String: String] = [:]) -> Wire.APILog {
        Wire.APILog(durationMs: 42, error: nil, fullSize: 4096, id: UUID(), method: "post", reqBody: Data("{\"a\":1}".utf8),
                    reqHeaders: headers, resBody: Data([0xFF, 0xFE]), resHeaders: ["Set-Cookie": "sid=1"],
                    status: 201, truncated: true, ts: ts, url: url)
    }

    private func record(_ type: WireType, _ body: Data, session: UUID = UUID(), seq: UInt64 = 1) -> DeviceLink.Record {
        DeviceLink.Record(type: type, body: body, sessionId: session, seq: seq, isReplay: false)
    }

    func testConsoleRecordMapsWithStableId() throws {
        let sid = UUID()
        let c = Wire.ConsoleRecord(category: "net", file: "A.swift", level: .warning, line: 12, message: "slow",
                                   subsystem: "com.example", ts: 1_700_000_000_123)
        guard case .console(let lines)? = DisplayRecord(record(.consoleLog, try Wire.encode(c), session: sid, seq: 7)),
              let line = lines.first, lines.count == 1 else {
            return XCTFail("not a console line")
        }
        XCTAssertEqual(line.id, "\(sid.uuidString)-7")
        XCTAssertEqual(line.timestamp, 1_700_000_000_123)
        XCTAssertEqual(line.level, "warning")
        XCTAssertEqual(line.subsystem, "com.example · net")
        XCTAssertEqual(line.sourceFile, "A.swift")
        XCTAssertEqual(line.sourceLine, 12)
    }

    func testAPIRecordMapping() throws {
        let a = apiLog("https://api.example.com/x?q=1", ts: 1_700_000_000_000, headers: ["Authorization": "Bearer t"])
        guard case .api(let r)? = DisplayRecord(record(.apiLog, try Wire.encode(a))) else { return XCTFail("not api") }
        XCTAssertEqual(r.id, a.id.uuidString)
        XCTAssertEqual(r.method, "POST")
        XCTAssertEqual(r.statusCode, 201)
        XCTAssertEqual(r.requestBody, "{\"a\":1}")
        XCTAssertEqual(r.responseBody, "<2 bytes, binary>")
        XCTAssertEqual(r.durationMs, 42)
        XCTAssertEqual(r.sizeBytes, 4096)
        XCTAssertTrue(r.truncated)
    }

    func testPerfAndUnknownTypes() throws {
        let p = Wire.PerfMetrics(cpu: 12.5, fps: 60, memMB: 210, threads: 9, ts: 5)
        guard case .perf(let s)? = DisplayRecord(record(.perfMetrics, try Wire.encode(p))) else { return XCTFail("not perf") }
        XCTAssertEqual(s.cpuUsage, 12.5)
        XCTAssertEqual(s.memoryUsedMB, 210)
        XCTAssertEqual(s.fps, 60)
        XCTAssertEqual(s.threads, 9)
        XCTAssertNil(DisplayRecord(record(.heartbeat, Data("{}".utf8))))
        XCTAssertNil(DisplayRecord(record(.consoleLog, Data("not json".utf8))))
    }

    func testScreenFrameFromChunk() {
        let id = UUID()
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let chunk = ScreenshotChunkHeader(id: id, width: 390, height: 844).encode(jpeg: jpeg)
        let frame = ScreenFrame(chunk: chunk, receivedAt: 99)
        XCTAssertEqual(frame?.id, id)
        XCTAssertEqual(frame?.jpeg, jpeg)
        XCTAssertEqual(frame?.width, 390)
        XCTAssertEqual(frame?.orientation, "portrait")
        XCTAssertNil(ScreenFrame(chunk: Data([1, 2, 3]), receivedAt: 0))
    }

    func testHARMasksCredentialHeaders() throws {
        let a = apiLog("https://api.example.com/me", ts: 1, headers: ["Authorization": "Bearer secret", "Accept": "*/*"])
        let plain = String(decoding: LogStoreHAR.document(from: [a], creatorName: "T", creatorVersion: "1"), as: UTF8.self)
        XCTAssertTrue(plain.contains("Bearer secret"))
        let masked = String(decoding: LogStoreHAR.document(from: [a], creatorName: "T", creatorVersion: "1",
                                                           maskAuthorization: true), as: UTF8.self)
        XCTAssertFalse(masked.contains("Bearer secret"))
        XCTAssertFalse(masked.contains("sid=1"))
        XCTAssertTrue(masked.contains(LogStoreHAR.maskedValue))
        XCTAssertTrue(masked.contains("*/*"))
    }

    /// F1 (real iPhone): the SDK sends `consoleLog` as an array (50 ms batch, PROTOCOL.md 0x10).
    /// Every line must reach the Console, each with its own stable id.
    func testConsoleBatchGivesEveryLine() throws {
        let sid = UUID()
        let batch = (1...3).map {
            Wire.ConsoleRecord(category: "tick", file: nil, level: $0 == 2 ? .error : .info, line: nil,
                               message: "soak tick #\($0)", subsystem: "Soak", ts: Int64(1_000 + $0))
        }
        guard case .console(let lines)? = DisplayRecord(record(.consoleLog, try Wire.encode(batch), session: sid, seq: 9)) else {
            return XCTFail("batch dropped")
        }
        XCTAssertEqual(lines.map(\.message), ["soak tick #1", "soak tick #2", "soak tick #3"])
        XCTAssertEqual(lines.map(\.id), ["\(sid.uuidString)-9", "\(sid.uuidString)-9-1", "\(sid.uuidString)-9-2"])
        XCTAssertNil(DisplayRecord(record(.consoleLog, Data("[]".utf8))))
    }

    func testConsoleBatchStoredAsOneSearchableRow() throws {
        let batch = [
            Wire.ConsoleRecord(category: nil, file: nil, level: .info, line: nil, message: "first", subsystem: nil, ts: 10),
            Wire.ConsoleRecord(category: nil, file: nil, level: .fault, line: nil, message: "second", subsystem: nil, ts: 11),
        ]
        let e = LogStore.event(from: record(.consoleLog, try Wire.encode(batch)), nowMs: 0)
        XCTAssertEqual(e.kind, .console)
        XCTAssertEqual(e.ts, 10)
        XCTAssertEqual(e.level, "fault")
        XCTAssertEqual(e.summary, "first (+1)")
        XCTAssertEqual(e.message, "first\nsecond")
    }

    func testMultiSessionHARAndArchiveDisplayRecords() throws {
        let store = LogStore(config: LogStore.Config(url: dir.appendingPathComponent("store.sqlite")))
        defer { store.close() }
        let s1 = UUID(), s2 = UUID()
        let now = LogStore.ms(Date())
        for (sid, name) in [(s1, "Dev iPhone"), (s2, "Dev iPhone")] {
            store.beginSession(LogStore.Session(id: sid, deviceId: UUID(), deviceName: name, bundleId: "com.example.app",
                                                appVersion: "1.0 (1)", startedAt: now, endedAt: nil, path: "usb"))
        }
        store.append(record(.apiLog, try Wire.encode(apiLog("https://e.com/late", ts: 20)), session: s1, seq: 1))
        store.append(record(.apiLog, try Wire.encode(apiLog("https://e.com/early", ts: 10)), session: s2, seq: 1))
        let c = Wire.ConsoleRecord(category: nil, file: nil, level: .info, line: nil, message: "hi", subsystem: nil, ts: 15)
        store.append(record(.consoleLog, try Wire.encode(c), session: s1, seq: 2))

        let har = try JSONDecoder().decode(LogStoreHAR.Root.self, from: store.exportHAR(sessionIds: [s1, s2]))
        XCTAssertEqual(har.log.entries.map(\.request.url), ["https://e.com/early", "https://e.com/late"])

        let url = dir.appendingPathComponent("one.ttbsession")
        try store.exportSession(s1, to: url)
        let archive = try LogStore.openArchive(url)
        defer { archive.close() }
        let records = archive.displayRecords(sessionId: s1)
        XCTAssertEqual(records.count, 2)
        guard case .api(let r) = records[0], case .console(let lines) = records[1] else { return XCTFail("order") }
        XCTAssertEqual(r.url, "https://e.com/late")
        XCTAssertEqual(lines.map(\.message), ["hi"])
    }
}
